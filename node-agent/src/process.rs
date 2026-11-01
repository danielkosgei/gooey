//! Spawns an OS process and watches it for exit on a dedicated thread,
//! so a crash is *detected* rather than silently leaving a VM's status
//! stale. Deliberately doesn't share the `Child` handle between the
//! monitor thread and whoever wants to stop the process: `Child::wait`
//! blocks while holding `&mut self`, so a shared `Mutex<Child>` would
//! make an external stop request block until the process happened to
//! exit on its own - exactly backwards. Instead the monitor thread owns
//! `Child` outright, and stopping is done by signalling the raw pid
//! (which needs no access to the `Child` at all), so `wait()` on the
//! monitor thread just naturally returns once that succeeds.

use std::io;
use std::process::{Child, Command, Stdio};
use std::sync::mpsc::Sender;
use std::thread;

#[derive(Debug, Clone)]
pub enum ProcessEvent {
    Exited {
        id: String,
        success: bool,
        code: Option<i32>,
    },
}

pub struct ProcessHandle {
    pid: u32,
}

impl ProcessHandle {
    // Not read by this crate yet - useful for logging/diagnostics. (The
    // :observer/:recon-style runtime instrumentation turned out not to
    // be about this OS process at all: it samples the BEAM *inside* the
    // VM, which `observe.rs` relays - see control-plane/docs/node-observability.md.)
    #[allow(dead_code)]
    pub fn pid(&self) -> u32 {
        self.pid
    }

    /// Asks the process to shut down. Not guaranteed to succeed by
    /// itself - callers that need a hard guarantee should follow up
    /// with `kill` after a grace period.
    pub fn terminate(&self) -> io::Result<()> {
        self.signal(libc::SIGTERM)
    }

    /// Unconditionally ends the process.
    pub fn kill(&self) -> io::Result<()> {
        self.signal(libc::SIGKILL)
    }

    fn signal(&self, signal: i32) -> io::Result<()> {
        let result = unsafe { libc::kill(self.pid as libc::pid_t, signal) };
        if result == 0 {
            Ok(())
        } else {
            Err(io::Error::last_os_error())
        }
    }
}

/// Spawns `binary args...`, and reports its exit (however it happens -
/// natural exit, crash, or a signal sent via the returned handle) on
/// `on_exit`. The id is just a label threaded through to the event so
/// the receiver knows which VM it's about.
///
/// `stdout`/`stderr` are caller-supplied rather than hardcoded to
/// `Stdio::null()`: for a firecracker child, stdout is where a
/// `console=ttyS0` guest's serial output actually lands on the host
/// side (see node-agent/src/vm_manager.rs's `FirecrackerLauncher`,
/// which points both at a per-VM log file) - discarding it would mean
/// that output has nowhere to go.
pub fn spawn_and_monitor(
    binary: &str,
    args: &[String],
    id: String,
    stdout: Stdio,
    stderr: Stdio,
    on_exit: Sender<ProcessEvent>,
) -> io::Result<ProcessHandle> {
    let child: Child = Command::new(binary)
        .args(args)
        .stdin(Stdio::null())
        .stdout(stdout)
        .stderr(stderr)
        .spawn()?;

    let pid = child.id();

    thread::Builder::new()
        .name(format!("vm-monitor-{id}"))
        .spawn(move || {
            let mut child = child;
            let event = match child.wait() {
                Ok(status) => ProcessEvent::Exited {
                    id,
                    success: status.success(),
                    code: status.code(),
                },
                // The only realistic failure here is the process already
                // being gone by the time we call wait() - still exited,
                // just with no status to report.
                Err(_) => ProcessEvent::Exited {
                    id,
                    success: false,
                    code: None,
                },
            };
            let _ = on_exit.send(event);
        })?;

    Ok(ProcessHandle { pid })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::mpsc;
    use std::time::Duration;

    #[test]
    fn reports_natural_exit_with_success() {
        let (tx, rx) = mpsc::channel();
        spawn_and_monitor(
            "true",
            &[],
            "vm-a".to_string(),
            Stdio::null(),
            Stdio::null(),
            tx,
        )
        .unwrap();

        let event = rx.recv_timeout(Duration::from_secs(5)).unwrap();
        match event {
            ProcessEvent::Exited { id, success, .. } => {
                assert_eq!(id, "vm-a");
                assert!(success);
            }
        }
    }

    #[test]
    fn reports_natural_exit_with_failure() {
        let (tx, rx) = mpsc::channel();
        spawn_and_monitor(
            "false",
            &[],
            "vm-b".to_string(),
            Stdio::null(),
            Stdio::null(),
            tx,
        )
        .unwrap();

        let event = rx.recv_timeout(Duration::from_secs(5)).unwrap();
        match event {
            ProcessEvent::Exited { success, .. } => assert!(!success),
        }
    }

    #[test]
    fn terminate_causes_the_monitor_to_report_exit() {
        let (tx, rx) = mpsc::channel();
        let handle = spawn_and_monitor(
            "sleep",
            &["30".to_string()],
            "vm-c".to_string(),
            Stdio::null(),
            Stdio::null(),
            tx,
        )
        .unwrap();

        handle.terminate().unwrap();

        let event = rx.recv_timeout(Duration::from_secs(5)).unwrap();
        match event {
            ProcessEvent::Exited { success, id, .. } => {
                assert_eq!(id, "vm-c");
                // Killed by SIGTERM, not a clean exit.
                assert!(!success);
            }
        }
    }

    #[test]
    fn kill_forcibly_ends_a_process_that_ignores_terminate() {
        let (tx, rx) = mpsc::channel();
        // `sleep` doesn't trap SIGTERM specially, but this exercises the
        // "escalate to kill" path a real launcher would use after a
        // grace period the process didn't respond to in time.
        let handle = spawn_and_monitor(
            "sleep",
            &["30".to_string()],
            "vm-d".to_string(),
            Stdio::null(),
            Stdio::null(),
            tx,
        )
        .unwrap();

        handle.kill().unwrap();

        let event = rx.recv_timeout(Duration::from_secs(5)).unwrap();
        match event {
            ProcessEvent::Exited { id, .. } => assert_eq!(id, "vm-d"),
        }
    }
}
