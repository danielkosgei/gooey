//! PID 1 for the Gooey BEAM-release microVM image.
//!
//! No supervisor framework and no interactive shell of its own - this
//! exists to do exactly what a minimal Firecracker guest needs before
//! running the erlang-shipment release, and to make sure the VM's guest
//! (and therefore Firecracker's own host-side process - see
//! node-agent/src/process.rs, which currently spawns firecracker with
//! `Stdio::null()`, a gap this component's docs call out rather than
//! silently work around) exits cleanly when the release does, instead of
//! hanging.
//!
//! Why exec the shipment's own `entrypoint.sh` instead of reimplementing
//! its logic (locating `erts-<vsn>/bin/erlexec`, building `-boot` args,
//! ...) here in Rust? That logic belongs to Gleam and can change across
//! OTP/Gleam versions (the erts directory name alone is version-specific),
//! so reimplementing it here would silently drift out of sync with
//! whatever `gleam export erlang-shipment` actually produces. Running the
//! shipment's own script unmodified costs one statically-linked shell
//! (BusyBox `ash`, see rootfs/build-rootfs.sh) in exchange for staying
//! decoupled from release-format details that aren't this component's to
//! own.
//!
//! That script is run as `sh entrypoint.sh`, not exec'd directly, for a
//! real reason found via a real bare-metal boot (not guessed): a fresh
//! `gleam export erlang-shipment`'s `entrypoint.sh` starts with two
//! SPDX license-header comment lines *before* its `#!/bin/sh` line.
//! The kernel's binfmt_script loader requires `#!` to be the literal
//! first two bytes of the file - anything else and it falls through
//! every binfmt handler and execve() fails with ENOEXEC ("Exec format
//! error"), which is exactly what a direct `Command::new(entrypoint)`
//! hit. A shell invoked explicitly doesn't care where the shebang line
//! sits (or whether there is one) - it just interprets the file as a
//! script from the top, comment lines included.

use std::ffi::CString;
use std::fs::File;
use std::io;
use std::os::unix::io::AsRawFd;
use std::process::Command;

/// Where rootfs/build-rootfs.sh stages the erlang-shipment tree.
const RELEASE_ENTRYPOINT: &str = "/release/entrypoint.sh";

/// Where the shared Erlang/OTP runtime drive gets mounted - the mount
/// point `rootfs/build-rootfs.sh` stages, and the `--prefix=/erlang`
/// baked into `erlang/build.sh`'s own build (its `erl`/`erlc`/... wrapper
/// scripts have this exact absolute path compiled in - see
/// erlang/Dockerfile).
const ERLANG_MOUNT_POINT: &str = "/erlang";

/// entrypoint.sh's own `exec erl ...` relies on finding it via PATH,
/// same as its `dirname` call relies on BusyBox already being there.
const ERLANG_BIN_DIR: &str = "/erlang/bin";

/// Firecracker attaches drives in the order `node-agent`'s own
/// `configure_and_start` registers them with its API (see
/// node-agent/src/vm_manager.rs) - the root drive first, the shared
/// runtime drive second - and the kernel enumerates virtio-blk devices
/// in that same registration order, making this deterministically
/// `vdb` rather than something this component has to discover at
/// runtime. `node-agent`'s own `configure_and_start` is what actually
/// guarantees the ordering; this constant just has to agree with it.
const ERLANG_DRIVE_DEVICE: &str = "/dev/vdb";

/// Matches node-agent's boot_args (`console=ttyS0 ...` - see
/// node-agent/src/vm_manager.rs's `configure_and_start`). Not read from
/// the kernel cmdline here: init doesn't need to parse `console=` itself
/// since the kernel already used it to pick a console for pid 1's
/// inherited fds. This constant exists so init can *also* explicitly
/// (re)attach fd 0/1/2 to it - see `attach_console`.
const CONSOLE_DEVICE: &str = "/dev/ttyS0";

fn main() {
    mount_pseudo_filesystems();
    mount_erlang_drive();
    attach_console();

    log("booting release");

    // `run` is required, not optional: gleam's entrypoint.sh has no
    // implicit default action. Its own `COMMAND="${1-default}"` falls
    // back to the literal string "default" when no argument is given,
    // which its case statement treats as invalid usage - printing a
    // usage message and exiting 1 without ever reaching `erl` - found
    // by actually running a real exported entrypoint.sh with no
    // arguments, not guessed. "run" (as opposed to "shell", the only
    // other valid subcommand) is what starts the release non-interactively.
    let child = match Command::new("/bin/sh")
        .arg(RELEASE_ENTRYPOINT)
        .arg("run")
        .env("PATH", format!("/bin:/sbin:{ERLANG_BIN_DIR}"))
        .spawn()
    {
        Ok(child) => child,
        Err(e) => fatal(&format!("failed to start {RELEASE_ENTRYPOINT}: {e}")),
    };
    let release_pid = child.id() as libc::pid_t;

    let release_status = reap_until(release_pid);

    // We already collected the release's exit status ourselves via the
    // waitpid loop above (necessary since other reparented orphans may
    // also need reaping) - drop `child` without a second wait() call,
    // which would just fail with ECHILD now that it's already reaped.
    drop(child);

    report_exit(release_status);
    power_off();
}

fn mount_pseudo_filesystems() {
    // /proc and /sys are needed by ERTS itself (process introspection,
    // CPU topology at scheduler startup) - treated as fatal rather than
    // booting a release into an environment it doesn't expect.
    mount_or_fatal(
        "proc",
        "/proc",
        "proc",
        libc::MS_NOSUID | libc::MS_NOEXEC | libc::MS_NODEV,
    );
    mount_or_fatal(
        "sysfs",
        "/sys",
        "sysfs",
        libc::MS_NOSUID | libc::MS_NOEXEC | libc::MS_NODEV,
    );

    // Deliberately *not* MS_NODEV here (unlike /proc and /sys above) -
    // this is exactly the filesystem whose whole job is exposing device
    // nodes. The kernel config enables CONFIG_DEVTMPFS_MOUNT, so this
    // has often already happened before init even runs; EBUSY just means
    // that, not a real failure.
    match mount("devtmpfs", "/dev", "devtmpfs", libc::MS_NOSUID) {
        Ok(()) => {}
        Err(e) if e.raw_os_error() == Some(libc::EBUSY) => {}
        Err(e) => fatal(&format!("mount /dev (devtmpfs) failed: {e}")),
    }
}

/// Mounts the shared Erlang/OTP runtime drive read-only (see
/// rootfs/build-rootfs.sh's `/erlang` mount point and
/// build-erts-drive.sh's own image), the same drive shared unmodified
/// across every VM on a node, matching `is_read_only: true` on the
/// Firecracker side (see node-agent/src/vm_manager.rs).
///
/// Deliberately *not* fatal on failure, unlike /proc and /sys above.
/// A missing/failed-to-mount runtime drive means entrypoint.sh's own
/// `exec erl` will fail with a plain "not found" once it actually runs,
/// a real, debuggable outcome via the release's own exit status (see
/// `report_exit`), consistent with this component's existing philosophy
/// of always reaching `power_off` and letting the release's own outcome
/// carry the diagnosis (see docs/design.md's "no auto-fallback-to-shell"
/// note) rather than init itself refusing to boot further. This also
/// keeps `verify/boot-time-test.sh`'s single-drive synthetic boots
/// (deliberately not exercising the full release path, see
/// docs/design.md §4) working unchanged: they have no second drive to
/// mount at all, and were never meant to.
fn mount_erlang_drive() {
    match mount(
        ERLANG_DRIVE_DEVICE,
        ERLANG_MOUNT_POINT,
        "ext4",
        libc::MS_RDONLY,
    ) {
        Ok(()) => {}
        Err(e) => log(&format!(
            "mount {ERLANG_DRIVE_DEVICE} on {ERLANG_MOUNT_POINT} failed (non-fatal, release will fail to find erl): {e}"
        )),
    }
}

fn mount(source: &str, target: &str, fstype: &str, flags: libc::c_ulong) -> io::Result<()> {
    let source = CString::new(source).unwrap();
    let target = CString::new(target).unwrap();
    let fstype = CString::new(fstype).unwrap();
    let ret = unsafe {
        libc::mount(
            source.as_ptr(),
            target.as_ptr(),
            fstype.as_ptr(),
            flags,
            std::ptr::null(),
        )
    };
    if ret == 0 {
        Ok(())
    } else {
        Err(io::Error::last_os_error())
    }
}

fn mount_or_fatal(source: &str, target: &str, fstype: &str, flags: libc::c_ulong) {
    if let Err(e) = mount(source, target, fstype, flags) {
        fatal(&format!("mount {target} ({fstype}) failed: {e}"));
    }
}

/// Best-effort: (re)attaches fd 0/1/2 to the serial console. Pid 1
/// normally already inherits `/dev/console` from the kernel's own
/// `console=` handling, but that depends on a device node existing
/// *before* the kernel opens it for pid 1's stdio - not guaranteed this
/// early relative to devtmpfs being mounted. Explicitly opening
/// `/dev/ttyS0` here (after `mount_pseudo_filesystems`, so it's
/// guaranteed to exist) means both init's own log lines and the
/// release's inherited stdout/stderr reliably reach the same place
/// regardless of what the kernel managed to set up before exec'ing
/// `/init`.
fn attach_console() {
    let console = match File::options().read(true).write(true).open(CONSOLE_DEVICE) {
        Ok(f) => f,
        // Nothing to log this failure *to* yet - fall through with
        // whatever fds pid 1 already inherited.
        Err(_) => return,
    };
    let fd = console.as_raw_fd();
    unsafe {
        libc::dup2(fd, 0);
        libc::dup2(fd, 1);
        libc::dup2(fd, 2);
    }
    // `console`'s own fd is closed when it drops here; fd 0/1/2 above
    // are independent dup'd fds referring to the same open file
    // description, so they stay open.
}

/// Reaps every child until the release's own pid exits, discarding the
/// status of anything else along the way (orphans reparented to pid 1 -
/// normal init housekeeping, not expected in practice for a single-app
/// image, but incorrect not to handle).
fn reap_until(release_pid: libc::pid_t) -> libc::c_int {
    loop {
        let mut status: libc::c_int = 0;
        let reaped = unsafe { libc::waitpid(-1, &mut status, 0) };
        if reaped == release_pid {
            return status;
        }
        if reaped == -1 {
            // No children left to wait for at all - shouldn't happen
            // while the release itself is presumably still running, but
            // don't spin forever if it does.
            return status;
        }
    }
}

fn report_exit(status: libc::c_int) {
    log(&format!("release exited {}", describe_exit(status)));
}

/// Split out from `report_exit` purely so the wait-status decoding
/// (`WIFEXITED`/`WEXITSTATUS`/`WIFSIGNALED`/`WTERMSIG` - real libc
/// macros wrapping bit tests on the raw status `waitpid(2)` fills in,
/// not something this component invents) has something testable to
/// check against known-good encodings without needing an actual
/// `fork`/`waitpid` in the test itself.
fn describe_exit(status: libc::c_int) -> String {
    if libc::WIFEXITED(status) {
        format!("status=exit code={}", libc::WEXITSTATUS(status))
    } else if libc::WIFSIGNALED(status) {
        format!("status=signal signal={}", libc::WTERMSIG(status))
    } else {
        format!("status=unknown raw={status}")
    }
}

fn log(msg: &str) {
    eprintln!("init: {msg}");
}

fn fatal(msg: &str) -> ! {
    eprintln!("init: fatal: {msg}");
    power_off();
}

/// Shuts the guest down so Firecracker's own process exits, rather than
/// leaving pid 1 hung with no supervising process left - see the "Init
/// crash handling" gotcha in this component's docs.
///
/// Uses `reboot(RB_AUTOBOOT)` (restart), not `RB_POWER_OFF`, found via a
/// real bare-metal boot (not guessed): this kernel has no registered
/// `pm_power_off` handler (no ACPI - this is a minimal Firecracker
/// guest config), so a poweroff request silently falls back to
/// `machine_halt()` - a plain `hlt` loop the reboot(2) syscall never
/// returns from, entirely inside the kernel. Firecracker doesn't treat
/// a halted-but-still-running guest as shut down at all, so its own
/// process never exits either - the VM just sits there. A restart
/// request, with no working reset controller on this platform, falls
/// back to the kernel's own last-resort x86 reset path: deliberately
/// triple-faulting the CPU. That IS what Firecracker watches for
/// (`KVM_EXIT_SHUTDOWN`) to know the guest is done and exit cleanly.
fn power_off() -> ! {
    unsafe {
        libc::sync();
        libc::reboot(libc::RB_AUTOBOOT);
    }
    // reboot(2) doesn't return on success. Getting here means it failed
    // (e.g. missing CAP_SYS_BOOT, which shouldn't happen for pid 1) -
    // halt instead of returning into undefined-flow territory.
    eprintln!("init: fatal: reboot(RB_AUTOBOOT) failed, halting");
    loop {
        unsafe { libc::pause() };
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn describes_a_normal_exit() {
        // Linux's wait-status encoding for a normal exit: the exit code
        // sits in the high byte, low byte 0 - exactly what waitpid(2)
        // itself would hand `report_exit` for a process that called
        // `exit(42)`.
        let status = 42 << 8;
        assert_eq!(describe_exit(status), "status=exit code=42");
    }

    #[test]
    fn describes_a_signal_exit() {
        // The low 7 bits carry the terminating signal number, with no
        // core-dump bit (bit 7) set - what waitpid(2) reports for a
        // process killed by SIGTERM, as `power_off`'s own `kill` path
        // in a real deployment might do to a hung release.
        let status = libc::SIGTERM;
        assert_eq!(
            describe_exit(status),
            format!("status=signal signal={}", libc::SIGTERM)
        );
    }

    #[test]
    fn describes_an_unrecognized_status() {
        // Bit pattern that is neither a normal exit (low byte 0) nor a
        // plain signal death (WIFSIGNALED requires the low 7 bits to be
        // nonzero *and* not 0x7f) - e.g. a "stopped" status (0x7f in the
        // low byte), which this init has no use for but shouldn't
        // misreport as an exit code or a signal number.
        let status = 0x7f;
        assert_eq!(
            describe_exit(status),
            format!("status=unknown raw={status}")
        );
    }
}
