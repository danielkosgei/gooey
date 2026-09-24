//! The per-host registry of VMs: start/stop/status, and the bookkeeping
//! that turns a process exit event into an updated status. This is the
//! `simple_one_for_one`-style dynamic supervisor the task brief asks
//! for, built with plain Rust concurrency primitives rather than OTP -
//! see docs/design.md for why (this agent is a Rust process, not a BEAM
//! node).
//!
//! How a VM actually gets launched is behind the `Launcher` trait so
//! this module's own bookkeeping (registry state, status transitions,
//! exit handling) can be tested without a real `firecracker` binary,
//! `/dev/kvm`, or root - none of which this sandbox has (see
//! docs/design.md). `FirecrackerLauncher` is the real production
//! implementation; tests use fakes.

use crate::firecracker;
use crate::image_cache::{ImageCache, ImageKind};
use crate::network;
use crate::process::{self, ProcessEvent, ProcessHandle};
use crate::vm_rootfs;
use std::collections::HashMap;
use std::fmt;
use std::path::PathBuf;
use std::process::Stdio;
use std::sync::mpsc::{self, Sender};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::Duration;

#[derive(Debug, Clone)]
pub struct VmConfig {
    pub vm_id: String,
    pub kernel_source: String,
    pub kernel_sha256: String,
    pub rootfs_source: String,
    pub rootfs_sha256: String,
    /// The shared Erlang/OTP runtime drive (see
    /// image-pipeline/rootfs/build-erts-drive.sh) - the same source/
    /// checksum for every deployed app, so `ImageCache`'s own sha256
    /// content-addressing (see image_cache.rs) fetches and stores it
    /// exactly once per node regardless of how many different apps
    /// end up running there.
    pub erts_source: String,
    pub erts_sha256: String,
    pub vcpu_count: u32,
    pub mem_size_mib: u32,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum VmStatus {
    Starting,
    Running,
    Stopping,
    Stopped,
    Crashed(String),
}

#[derive(Debug)]
pub enum VmError {
    AlreadyExists(String),
    NotFound(String),
    Launch(String),
    Io(String),
}

impl fmt::Display for VmError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            VmError::AlreadyExists(id) => write!(f, "a VM with id {id} is still starting, running or stopping"),
            VmError::NotFound(id) => write!(f, "no VM with id {id}"),
            VmError::Launch(reason) => write!(f, "failed to launch: {reason}"),
            VmError::Io(reason) => write!(f, "I/O error: {reason}"),
        }
    }
}

/// How a VM's OS process actually gets started. Production code should
/// use `FirecrackerLauncher`; tests inject a fake (see the module doc
/// comment for why).
pub trait Launcher: Send + Sync {
    fn launch(
        &self,
        config: &VmConfig,
        on_exit: Sender<ProcessEvent>,
    ) -> Result<ProcessHandle, String>;

    /// Called after the VM's process has exited/been stopped, to release
    /// anything `launch` acquired (tap device, etc). Not called if
    /// `launch` itself failed - the launcher is responsible for
    /// cleaning up after its own failed attempts before returning.
    fn cleanup(&self, _vm_id: &str) {}

    /// Best-effort refinement of a spontaneous exit's Crashed/Stopped
    /// classification using launcher-specific detail the bare process
    /// exit code can't provide. Firecracker's own exit code reflects
    /// *Firecracker's* clean shutdown, not the release's - a release
    /// that crashes can still leave Firecracker exiting 0, since init
    /// always calls `reboot(RB_POWER_OFF)` regardless of the release's
    /// exit status (see docs/design.md §1b). Returning `None` means "no
    /// better info available" - falls back to the process exit code.
    fn release_crash_reason(&self, _vm_id: &str) -> Option<String> {
        None
    }

    /// The guest's own point-to-point IP, if this launcher can compute
    /// one - `network::tap_addresses` is a pure function of
    /// (node_id, vm_id), so the real launcher never needs to look
    /// anything up; `None` only for a launcher (tests) that has no
    /// real network story at all. See `hotupgrade.rs`'s own doc
    /// comment on why this is what makes a hot-upgrade relay reachable
    /// with no WireGuard mesh changes needed.
    fn guest_ip(&self, _vm_id: &str) -> Option<String> {
        None
    }
}

struct VmRecord {
    status: VmStatus,
    handle: Option<ProcessHandle>,
}

pub struct VmManager {
    vms: Arc<Mutex<HashMap<String, VmRecord>>>,
    launcher: Arc<dyn Launcher>,
    event_tx: Sender<ProcessEvent>,
}

impl VmManager {
    pub fn new(launcher: Arc<dyn Launcher>) -> Self {
        let vms: Arc<Mutex<HashMap<String, VmRecord>>> = Arc::new(Mutex::new(HashMap::new()));
        let (event_tx, event_rx) = mpsc::channel::<ProcessEvent>();

        let vms_for_thread = Arc::clone(&vms);
        let launcher_for_thread = Arc::clone(&launcher);
        thread::spawn(move || {
            for event in event_rx {
                match event {
                    ProcessEvent::Exited { id, success, code } => {
                        let was_stopping = vms_for_thread
                            .lock()
                            .unwrap()
                            .get(&id)
                            .map(|r| r.status == VmStatus::Stopping)
                            .unwrap_or(false);

                        // A deliberate stop always ends in Stopped. Otherwise,
                        // prefer the release's own exit status recovered from
                        // its console log (see `Launcher::release_crash_reason`)
                        // over Firecracker's own exit code, which can't tell a
                        // crashed release apart from a clean one.
                        let new_status = if was_stopping {
                            VmStatus::Stopped
                        } else if let Some(reason) = launcher_for_thread.release_crash_reason(&id)
                        {
                            VmStatus::Crashed(reason)
                        } else if success {
                            VmStatus::Stopped
                        } else {
                            VmStatus::Crashed(format!(
                                "process exited unexpectedly (code {code:?})"
                            ))
                        };

                        // Cleanup first: once the status reads Stopped/Crashed
                        // the id may be restarted (see `start_vm`), and a
                        // cleanup running after that would tear down the new
                        // VM's tap device and rootfs.
                        launcher_for_thread.cleanup(&id);
                        if let Some(record) = vms_for_thread.lock().unwrap().get_mut(&id) {
                            record.status = new_status;
                            record.handle = None;
                        }
                    }
                }
            }
        });

        VmManager {
            vms,
            launcher,
            event_tx,
        }
    }

    /// Starting an id whose VM has already stopped or crashed replaces
    /// that record - a restart, e.g. control-plane booting a crashed
    /// instance again under the same id. An id that is still starting,
    /// running or stopping is rejected.
    pub fn start_vm(&self, config: VmConfig) -> Result<(), VmError> {
        {
            let mut vms = self.vms.lock().unwrap();
            let in_use = vms.get(&config.vm_id).is_some_and(|r| {
                !matches!(r.status, VmStatus::Stopped | VmStatus::Crashed(_))
            });
            if in_use {
                return Err(VmError::AlreadyExists(config.vm_id));
            }
            vms.insert(
                config.vm_id.clone(),
                VmRecord {
                    status: VmStatus::Starting,
                    handle: None,
                },
            );
        }

        match self.launcher.launch(&config, self.event_tx.clone()) {
            Ok(handle) => {
                let mut vms = self.vms.lock().unwrap();
                if let Some(record) = vms.get_mut(&config.vm_id) {
                    record.status = VmStatus::Running;
                    record.handle = Some(handle);
                }
                Ok(())
            }
            Err(reason) => {
                self.vms.lock().unwrap().remove(&config.vm_id);
                Err(VmError::Launch(reason))
            }
        }
    }

    /// Graceful by default (`SIGTERM`); `force: true` skips straight to
    /// `SIGKILL`. A VM that's already stopped/crashed is not an error to
    /// "stop" again - the end state is the same either way.
    pub fn stop_vm(&self, vm_id: &str, force: bool) -> Result<(), VmError> {
        let handle = {
            let mut vms = self.vms.lock().unwrap();
            let record = vms
                .get_mut(vm_id)
                .ok_or_else(|| VmError::NotFound(vm_id.to_string()))?;
            record.status = VmStatus::Stopping;
            record.handle.take()
        };

        match handle {
            Some(handle) => {
                let result = if force {
                    handle.kill()
                } else {
                    handle.terminate()
                };
                result.map_err(|e| VmError::Io(e.to_string()))
            }
            // No process handle: either already stopped/crashed, or a
            // stop is already in flight. Either way, nothing more to do.
            None => Ok(()),
        }
    }

    pub fn status(&self, vm_id: &str) -> Option<VmStatus> {
        self.vms
            .lock()
            .unwrap()
            .get(vm_id)
            .map(|r| r.status.clone())
    }

    pub fn list(&self) -> Vec<(String, VmStatus)> {
        self.vms
            .lock()
            .unwrap()
            .iter()
            .map(|(id, record)| (id.clone(), record.status.clone()))
            .collect()
    }

    /// The registered, currently-`Running` VM's guest IP - `None` for
    /// an unknown or not-currently-running `vm_id` (relaying a
    /// hot-upgrade package to a VM that isn't up makes no sense, so
    /// `api.rs`'s own hot-upgrade route treats this the same as a
    /// plain 404, matching every other `/vms/:id` route's own
    /// not-found handling).
    pub fn guest_ip(&self, vm_id: &str) -> Option<String> {
        let is_running = matches!(
            self.vms.lock().unwrap().get(vm_id).map(|r| &r.status),
            Some(VmStatus::Running)
        );
        if !is_running {
            return None;
        }
        self.launcher.guest_ip(vm_id)
    }
}

/// The real launcher: fetches/verifies images, creates a tap device,
/// spawns `firecracker`, and drives its API to configure and start the
/// VM. See docs/design.md for the startup sequence and the addressing
/// scheme `network::tap_addresses` implements.
pub struct FirecrackerLauncher {
    pub firecracker_binary: String,
    pub runtime_dir: PathBuf,
    pub image_cache: ImageCache,
    pub node_id: String,
    pub api_ready_timeout: Duration,
}

impl Launcher for FirecrackerLauncher {
    fn launch(
        &self,
        config: &VmConfig,
        on_exit: Sender<ProcessEvent>,
    ) -> Result<ProcessHandle, String> {
        let kernel_path = self
            .image_cache
            .ensure_cached(
                ImageKind::Kernel,
                &config.kernel_source,
                &config.kernel_sha256,
            )
            .map_err(|e| format!("kernel image: {e}"))?;
        let cached_rootfs_path = self
            .image_cache
            .ensure_cached(
                ImageKind::Rootfs,
                &config.rootfs_source,
                &config.rootfs_sha256,
            )
            .map_err(|e| format!("rootfs image: {e}"))?;
        let erts_path = self
            .image_cache
            .ensure_cached(ImageKind::Erts, &config.erts_source, &config.erts_sha256)
            .map_err(|e| format!("erts image: {e}"))?;

        // The VM boots its own writable copy, never the cached image -
        // see vm_rootfs.rs.
        let rootfs_path = vm_rootfs::path_for(&self.runtime_dir, &config.vm_id);
        vm_rootfs::prepare(&cached_rootfs_path, &rootfs_path)
            .map_err(|e| format!("rootfs copy {}: {e}", rootfs_path.display()))?;

        let tap_name = tap_name_for(&config.vm_id);
        let addresses = network::tap_addresses(&self.node_id, &config.vm_id);
        if let Err(e) = network::create_tap(&tap_name, &addresses.host_cidr) {
            // Not `cleanup`: the tap may exist because it belongs to
            // someone else, so only undo the copy made above.
            let _ = vm_rootfs::remove(&rootfs_path);
            return Err(e.to_string());
        }

        let socket_path = firecracker::default_socket_path(&self.runtime_dir, &config.vm_id);
        let _ = std::fs::remove_file(&socket_path);

        let args = vec![
            "--api-sock".to_string(),
            socket_path.display().to_string(),
            "--id".to_string(),
            config.vm_id.clone(),
        ];

        // Firecracker's own stdout/stderr is where a `console=ttyS0`
        // guest's serial output actually lands on the host - route both
        // into a per-VM log file rather than discarding them (see
        // docs/design.md §1a), so console output is observable at all.
        let console_log_path =
            firecracker::default_console_log_path(&self.runtime_dir, &config.vm_id);
        let stdout_log = match std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(&console_log_path)
        {
            Ok(f) => f,
            Err(e) => {
                self.cleanup(&config.vm_id);
                return Err(format!(
                    "failed to open console log {}: {e}",
                    console_log_path.display()
                ));
            }
        };
        let stderr_log = match stdout_log.try_clone() {
            Ok(f) => f,
            Err(e) => {
                self.cleanup(&config.vm_id);
                return Err(format!("failed to duplicate console log handle: {e}"));
            }
        };

        let handle = match process::spawn_and_monitor(
            &self.firecracker_binary,
            &args,
            config.vm_id.clone(),
            Stdio::from(stdout_log),
            Stdio::from(stderr_log),
            on_exit,
        ) {
            Ok(handle) => handle,
            Err(e) => {
                self.cleanup(&config.vm_id);
                return Err(format!("failed to spawn firecracker: {e}"));
            }
        };

        if let Err(e) = self.configure_and_start(
            &socket_path,
            config,
            &tap_name,
            &addresses,
            &kernel_path,
            &rootfs_path,
            &erts_path,
        ) {
            let _ = handle.kill();
            self.cleanup(&config.vm_id);
            return Err(e.to_string());
        }

        Ok(handle)
    }

    /// Idempotent - also called for launch attempts that failed partway,
    /// so every step tolerates its resource not existing.
    fn cleanup(&self, vm_id: &str) {
        let _ = network::delete_tap(&tap_name_for(vm_id));
        let _ = std::fs::remove_file(firecracker::default_socket_path(&self.runtime_dir, vm_id));
        let _ = vm_rootfs::remove(&vm_rootfs::path_for(&self.runtime_dir, vm_id));
    }

    fn release_crash_reason(&self, vm_id: &str) -> Option<String> {
        let path = firecracker::default_console_log_path(&self.runtime_dir, vm_id);
        let console_log = std::fs::read_to_string(path).ok()?;
        parse_release_crash_reason(&console_log)
    }

    fn guest_ip(&self, vm_id: &str) -> Option<String> {
        Some(network::tap_addresses(&self.node_id, vm_id).guest_ip)
    }
}

impl FirecrackerLauncher {
    #[allow(clippy::too_many_arguments)]
    fn configure_and_start(
        &self,
        socket_path: &std::path::Path,
        config: &VmConfig,
        tap_name: &str,
        addresses: &network::TapAddresses,
        kernel_path: &std::path::Path,
        rootfs_path: &std::path::Path,
        erts_path: &std::path::Path,
    ) -> Result<(), firecracker::ClientError> {
        let client = firecracker::Client::new(socket_path);
        client.wait_until_ready(self.api_ready_timeout)?;
        client.set_boot_source(&kernel_path.display().to_string(), &boot_args(addresses))?;
        // Read-write, but this VM's own copy (see vm_rootfs.rs), never
        // the shared cached image.
        client.set_drive("rootfs", &rootfs_path.display().to_string(), true, false)?;
        // Registered *after* the root drive, deliberately: the kernel
        // enumerates virtio-blk devices in the order Firecracker's API
        // received them, and `image-pipeline/init/src/main.rs`'s own
        // `ERLANG_DRIVE_DEVICE` constant (`/dev/vdb`) depends on this
        // being the second drive registered, every time - not something
        // init can discover on its own. Read-only (`is_read_only:
        // true`): this is the same shared runtime drive attached
        // identically to every VM on this node, never written to by any
        // one of them.
        client.set_drive("erts", &erts_path.display().to_string(), false, true)?;
        client.set_machine_config(config.vcpu_count, config.mem_size_mib)?;
        client.set_network_interface("eth0", tap_name)?;
        client.start_instance()?;
        Ok(())
    }
}

/// Tap device names are capped at `IFNAMSIZ` (16 bytes on Linux,
/// including the null terminator) - a raw vm_id (a UUID) doesn't fit, so
/// this truncates to a short deterministic slice instead.
/// Scans a VM's console log for init's own exit-status line (see
/// `report_exit` in image-pipeline/init/src/main.rs, e.g. `init: release
/// exited status=exit code=1` or `status=signal signal=9`) to recover
/// the release's actual exit status - which Firecracker's own host-side
/// process exit code doesn't reflect (docs/design.md §1b). Returns
/// `None` for a clean exit (`status=exit code=0`) or when the line isn't
/// present at all (log unavailable, or the release crashed before init
/// could even log it).
fn parse_release_crash_reason(console_log: &str) -> Option<String> {
    let line = console_log
        .lines()
        .rev()
        .find(|l| l.contains("init: release exited "))?;
    if line.contains("status=exit code=0") {
        None
    } else {
        Some(line.trim().to_string())
    }
}

/// The guest's kernel command line. Its network comes from the kernel's
/// own static IP config (`CONFIG_IP_PNP`, see
/// image-pipeline/kernel/reference-configs/README.md), whose format is
/// positional: `ip=<client>:<server>:<gateway>:<netmask>:<hostname>:<device>:<autoconf>`.
/// An earlier version dropped the gateway field, which shifted the
/// netmask into the gateway slot and `off` into the device slot: the
/// kernel waited 12 seconds for a device named `off` and left `eth0`
/// unconfigured - found on the first real hot-upgrade run, where the
/// host couldn't reach the guest at all.
fn boot_args(addresses: &network::TapAddresses) -> String {
    let host_ip = addresses
        .host_cidr
        .split('/')
        .next()
        .unwrap_or(&addresses.host_cidr);
    format!(
        "console=ttyS0 reboot=k panic=1 ip={}::{host_ip}:255.255.255.252::eth0:off",
        addresses.guest_ip
    )
}

fn tap_name_for(vm_id: &str) -> String {
    let short: String = vm_id
        .chars()
        .filter(|c| c.is_ascii_alphanumeric())
        .take(10)
        .collect();
    format!("tap{short}")
}

#[cfg(test)]
pub mod test_support {
    use super::*;

    /// Spawns a real (but harmless) OS process in place of firecracker,
    /// so `VmManager`'s own bookkeeping - registry state, status
    /// transitions on start/stop/crash - can be tested against real
    /// process supervision without needing firecracker, `/dev/kvm`, or
    /// root.
    pub struct FakeLauncher {
        pub binary: String,
        pub args: Vec<String>,
        /// What `guest_ip` returns for every VM this launcher starts -
        /// `None` by default (most `VmManager` bookkeeping tests have no
        /// reason to care), `Some(addr)` for a test that needs a real,
        /// reachable stand-in for a guest (e.g. a hot-upgrade relay test
        /// pointing this at a real local `TcpListener`).
        pub guest_ip: Option<String>,
    }

    impl Default for FakeLauncher {
        fn default() -> Self {
            FakeLauncher {
                binary: "sleep".to_string(),
                args: vec!["30".to_string()],
                guest_ip: None,
            }
        }
    }

    impl Launcher for FakeLauncher {
        fn launch(
            &self,
            config: &VmConfig,
            on_exit: Sender<ProcessEvent>,
        ) -> Result<ProcessHandle, String> {
            process::spawn_and_monitor(
                &self.binary,
                &self.args,
                config.vm_id.clone(),
                Stdio::null(),
                Stdio::null(),
                on_exit,
            )
            .map_err(|e| e.to_string())
        }

        fn guest_ip(&self, _vm_id: &str) -> Option<String> {
            self.guest_ip.clone()
        }
    }

    /// Stands in for a launcher whose console log shows the release
    /// crashed even though the underlying process (`binary`) exits
    /// cleanly - exactly the docs/design.md §1b scenario where
    /// Firecracker's own exit code can't be trusted on its own.
    pub struct FakeLauncherWithCrashReason {
        pub binary: String,
        pub args: Vec<String>,
        pub crash_reason: String,
    }

    impl Launcher for FakeLauncherWithCrashReason {
        fn launch(
            &self,
            config: &VmConfig,
            on_exit: Sender<ProcessEvent>,
        ) -> Result<ProcessHandle, String> {
            process::spawn_and_monitor(
                &self.binary,
                &self.args,
                config.vm_id.clone(),
                Stdio::null(),
                Stdio::null(),
                on_exit,
            )
            .map_err(|e| e.to_string())
        }

        fn release_crash_reason(&self, _vm_id: &str) -> Option<String> {
            Some(self.crash_reason.clone())
        }
    }

    /// Exits at once (`false`) and takes a while to clean up, so a test
    /// can tell whether an exit becomes visible before cleanup is done.
    #[derive(Default)]
    pub struct SlowCleanupLauncher {
        pub cleaned_up: std::sync::atomic::AtomicBool,
    }

    impl Launcher for SlowCleanupLauncher {
        fn launch(
            &self,
            config: &VmConfig,
            on_exit: Sender<ProcessEvent>,
        ) -> Result<ProcessHandle, String> {
            process::spawn_and_monitor(
                "false",
                &[],
                config.vm_id.clone(),
                Stdio::null(),
                Stdio::null(),
                on_exit,
            )
            .map_err(|e| e.to_string())
        }

        fn cleanup(&self, _vm_id: &str) {
            thread::sleep(Duration::from_millis(200));
            self.cleaned_up
                .store(true, std::sync::atomic::Ordering::SeqCst);
        }
    }

    pub struct FailingLauncher;

    impl Launcher for FailingLauncher {
        fn launch(
            &self,
            _config: &VmConfig,
            _on_exit: Sender<ProcessEvent>,
        ) -> Result<ProcessHandle, String> {
            Err("simulated launch failure".to_string())
        }
    }

    pub fn config(vm_id: &str) -> VmConfig {
        VmConfig {
            vm_id: vm_id.to_string(),
            kernel_source: "file:///dev/null".to_string(),
            kernel_sha256: "unused-in-fake-launcher".to_string(),
            rootfs_source: "file:///dev/null".to_string(),
            rootfs_sha256: "unused-in-fake-launcher".to_string(),
            erts_source: "file:///dev/null".to_string(),
            erts_sha256: "unused-in-fake-launcher".to_string(),
            vcpu_count: 1,
            mem_size_mib: 128,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::test_support::*;
    use super::*;
    use std::time::Duration;

    fn wait_until(
        status: impl Fn() -> Option<VmStatus>,
        predicate: impl Fn(&VmStatus) -> bool,
    ) -> VmStatus {
        for _ in 0..100 {
            if let Some(s) = status()
                && predicate(&s)
            {
                return s;
            }
            thread::sleep(Duration::from_millis(20));
        }
        status().expect("VM should still be registered")
    }

    #[test]
    fn starting_a_vm_reaches_running() {
        let manager = VmManager::new(Arc::new(FakeLauncher::default()));
        manager.start_vm(config("vm-1")).unwrap();

        assert_eq!(manager.status("vm-1"), Some(VmStatus::Running));
    }

    #[test]
    fn starting_the_same_vm_id_twice_is_rejected() {
        let manager = VmManager::new(Arc::new(FakeLauncher::default()));
        manager.start_vm(config("vm-2")).unwrap();

        let result = manager.start_vm(config("vm-2"));
        assert!(matches!(result, Err(VmError::AlreadyExists(_))));
    }

    #[test]
    fn a_launch_failure_does_not_leave_a_registry_entry_behind() {
        let manager = VmManager::new(Arc::new(FailingLauncher));
        let result = manager.start_vm(config("vm-3"));

        assert!(matches!(result, Err(VmError::Launch(_))));
        assert_eq!(manager.status("vm-3"), None);
    }

    #[test]
    fn stopping_a_running_vm_transitions_to_stopped() {
        let manager = VmManager::new(Arc::new(FakeLauncher::default()));
        manager.start_vm(config("vm-4")).unwrap();

        manager.stop_vm("vm-4", false).unwrap();

        let status = wait_until(|| manager.status("vm-4"), |s| *s == VmStatus::Stopped);
        assert_eq!(status, VmStatus::Stopped);
    }

    #[test]
    fn a_process_that_exits_on_its_own_is_reported_as_crashed() {
        // `false` exits immediately with a non-zero status, standing in
        // for firecracker crashing on its own rather than being asked
        // to stop.
        let launcher = FakeLauncher {
            binary: "false".to_string(),
            args: vec![],
            guest_ip: None,
        };
        let manager = VmManager::new(Arc::new(launcher));
        manager.start_vm(config("vm-5")).unwrap();

        let status = wait_until(
            || manager.status("vm-5"),
            |s| matches!(s, VmStatus::Crashed(_)),
        );
        assert!(matches!(status, VmStatus::Crashed(_)));
    }

    #[test]
    fn a_release_crash_reason_overrides_a_clean_process_exit() {
        // `true` exits 0 (a clean Firecracker shutdown), but the launcher
        // reports a crash reason from the console log - the exit should
        // be classified as Crashed, not Stopped, matching the real
        // FirecrackerLauncher's behavior when init logs a nonzero release
        // exit status.
        let launcher = FakeLauncherWithCrashReason {
            binary: "true".to_string(),
            args: vec![],
            crash_reason: "init: release exited status=exit code=1".to_string(),
        };
        let manager = VmManager::new(Arc::new(launcher));
        manager.start_vm(config("vm-crash-reason")).unwrap();

        let status = wait_until(
            || manager.status("vm-crash-reason"),
            |s| matches!(s, VmStatus::Crashed(_)),
        );
        assert_eq!(
            status,
            VmStatus::Crashed("init: release exited status=exit code=1".to_string())
        );
    }

    #[test]
    fn a_crashed_vm_can_be_started_again_under_the_same_id() {
        let launcher = FakeLauncher {
            binary: "false".to_string(),
            args: vec![],
            guest_ip: None,
        };
        let manager = VmManager::new(Arc::new(launcher));
        manager.start_vm(config("vm-restart")).unwrap();
        wait_until(
            || manager.status("vm-restart"),
            |s| matches!(s, VmStatus::Crashed(_)),
        );

        manager.start_vm(config("vm-restart")).unwrap();
        assert_eq!(manager.status("vm-restart"), Some(VmStatus::Running));
    }

    #[test]
    fn a_stopped_vm_can_be_started_again_under_the_same_id() {
        let manager = VmManager::new(Arc::new(FakeLauncher::default()));
        manager.start_vm(config("vm-stop-start")).unwrap();
        manager.stop_vm("vm-stop-start", false).unwrap();
        wait_until(
            || manager.status("vm-stop-start"),
            |s| *s == VmStatus::Stopped,
        );

        manager.start_vm(config("vm-stop-start")).unwrap();
        assert_eq!(manager.status("vm-stop-start"), Some(VmStatus::Running));
    }

    #[test]
    fn cleanup_has_finished_by_the_time_an_exit_is_visible() {
        let launcher = Arc::new(SlowCleanupLauncher::default());
        let manager = VmManager::new(launcher.clone());
        manager.start_vm(config("vm-slow-cleanup")).unwrap();

        wait_until(
            || manager.status("vm-slow-cleanup"),
            |s| matches!(s, VmStatus::Crashed(_)),
        );
        assert!(launcher.cleaned_up.load(std::sync::atomic::Ordering::SeqCst));
    }

    #[test]
    fn stopping_an_unknown_vm_is_an_error() {
        let manager = VmManager::new(Arc::new(FakeLauncher::default()));
        let result = manager.stop_vm("does-not-exist", false);
        assert!(matches!(result, Err(VmError::NotFound(_))));
    }

    #[test]
    fn boot_args_put_each_static_ip_field_in_its_kernel_position() {
        let addresses = network::TapAddresses {
            host_cidr: "172.16.42.161/30".to_string(),
            guest_ip: "172.16.42.162".to_string(),
        };
        let args = boot_args(&addresses);
        let ip = args
            .split(' ')
            .find_map(|arg| arg.strip_prefix("ip="))
            .expect("an ip= argument");
        let fields: Vec<&str> = ip.split(':').collect();
        // client:server:gateway:netmask:hostname:device:autoconf
        assert_eq!(
            fields,
            vec![
                "172.16.42.162",
                "",
                "172.16.42.161",
                "255.255.255.252",
                "",
                "eth0",
                "off"
            ]
        );
        assert!(args.starts_with("console=ttyS0 reboot=k panic=1 "));
    }

    #[test]
    fn parse_release_crash_reason_is_none_for_a_clean_exit() {
        let log = "init: booting release\ninit: release exited status=exit code=0\n";
        assert_eq!(parse_release_crash_reason(log), None);
    }

    #[test]
    fn parse_release_crash_reason_reports_a_nonzero_exit_code() {
        let log = "init: booting release\ninit: release exited status=exit code=1\n";
        assert_eq!(
            parse_release_crash_reason(log),
            Some("init: release exited status=exit code=1".to_string())
        );
    }

    #[test]
    fn parse_release_crash_reason_reports_a_signal_death() {
        let log = "init: booting release\ninit: release exited status=signal signal=9\n";
        assert_eq!(
            parse_release_crash_reason(log),
            Some("init: release exited status=signal signal=9".to_string())
        );
    }

    #[test]
    fn parse_release_crash_reason_is_none_when_the_line_is_absent() {
        // Covers both "log unavailable" (fresh/empty file) and "release
        // crashed before init could even log the exit line".
        let log = "init: booting release\n";
        assert_eq!(parse_release_crash_reason(log), None);
    }

    #[test]
    fn list_reports_every_registered_vm() {
        let manager = VmManager::new(Arc::new(FakeLauncher::default()));
        manager.start_vm(config("vm-6")).unwrap();
        manager.start_vm(config("vm-7")).unwrap();

        let mut ids: Vec<String> = manager.list().into_iter().map(|(id, _)| id).collect();
        ids.sort();
        assert_eq!(ids, vec!["vm-6".to_string(), "vm-7".to_string()]);
    }
}
