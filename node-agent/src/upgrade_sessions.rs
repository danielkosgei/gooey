//! In-flight hot upgrades (and downgrades), one per VM at most.
//!
//! An upgrade's soak window runs for a minute or more, so the relay to
//! the guest agent (`hotupgrade.rs`) runs in the background: `POST
//! /vms/:id/hot-upgrade` starts a session and returns at once, and the
//! control plane polls `GET /vms/:id/hot-upgrade` for the events so far
//! and, eventually, the outcome. That's what lets it record each phase
//! as it happens (`upgrading -> soaking -> ...`) and pick an attempt up
//! again after a restart of its own. Sessions live in memory: if this
//! agent restarts, the control plane falls back to asking the guest
//! directly (`GET /vms/:id/release-status`).

use crate::hotupgrade::{Outcome, UpgradeError, UpgradeReport};
use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use std::thread;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SessionStatus {
    InProgress,
    Permanent,
    RolledBack(String),
    Failed(String),
    /// The guest went away before a final reply (the node halted or the
    /// VM stopped mid-upgrade).
    Lost(String),
}

impl SessionStatus {
    /// The wire name, as the control plane reads it.
    pub fn name(&self) -> &'static str {
        match self {
            SessionStatus::InProgress => "in_progress",
            SessionStatus::Permanent => "permanent",
            SessionStatus::RolledBack(_) => "rolled_back",
            SessionStatus::Failed(_) => "failed",
            SessionStatus::Lost(_) => "lost",
        }
    }

    pub fn detail(&self) -> String {
        match self {
            SessionStatus::InProgress | SessionStatus::Permanent => String::new(),
            SessionStatus::RolledBack(d) | SessionStatus::Failed(d) | SessionStatus::Lost(d) => d.clone(),
        }
    }
}

#[derive(Debug, Clone)]
pub struct Session {
    pub target_vsn: String,
    pub status: SessionStatus,
    pub events: Vec<String>,
}

#[derive(Clone, Default)]
pub struct Sessions {
    inner: Arc<Mutex<HashMap<String, Session>>>,
}

impl Sessions {
    /// Starts `run` in the background as `vm_id`'s session, handing it a
    /// callback that records each event as it arrives. `false` (and
    /// nothing started) if `vm_id` already has one in progress. A finished
    /// session is replaced.
    pub fn start<F>(&self, vm_id: &str, target_vsn: &str, run: F) -> bool
    where
        F: FnOnce(&mut dyn FnMut(&str)) -> Result<UpgradeReport, UpgradeError> + Send + 'static,
    {
        {
            let mut sessions = self.inner.lock().unwrap();
            if sessions
                .get(vm_id)
                .is_some_and(|s| s.status == SessionStatus::InProgress)
            {
                return false;
            }
            sessions.insert(
                vm_id.to_string(),
                Session {
                    target_vsn: target_vsn.to_string(),
                    status: SessionStatus::InProgress,
                    events: Vec::new(),
                },
            );
        }

        let inner = Arc::clone(&self.inner);
        let vm_id = vm_id.to_string();
        thread::spawn(move || {
            let events_to = Arc::clone(&inner);
            let events_vm = vm_id.clone();
            let mut on_event = move |event: &str| {
                if let Some(session) = events_to.lock().unwrap().get_mut(&events_vm) {
                    session.events.push(event.to_string());
                }
            };
            let (status, events) = match run(&mut on_event) {
                Ok(report) => {
                    let status = match report.outcome {
                        Outcome::Permanent => SessionStatus::Permanent,
                        Outcome::RolledBack(reasons) => SessionStatus::RolledBack(reasons),
                        Outcome::Failed(reason) => SessionStatus::Failed(reason),
                    };
                    (status, Some(report.events))
                }
                Err(UpgradeError::ConnectionLost(why)) => (SessionStatus::Lost(why), None),
                Err(e) => (SessionStatus::Failed(e.to_string()), None),
            };
            if let Some(session) = inner.lock().unwrap().get_mut(&vm_id) {
                session.status = status;
                // The finished report's own list is the complete record.
                if let Some(events) = events {
                    session.events = events;
                }
            }
        });
        true
    }

    pub fn get(&self, vm_id: &str) -> Option<Session> {
        self.inner.lock().unwrap().get(vm_id).cloned()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::mpsc;
    use std::time::Duration;

    fn wait_for_done(sessions: &Sessions, vm_id: &str) -> Session {
        for _ in 0..100 {
            let session = sessions.get(vm_id).unwrap();
            if session.status != SessionStatus::InProgress {
                return session;
            }
            thread::sleep(Duration::from_millis(10));
        }
        panic!("session never finished");
    }

    #[test]
    fn events_are_visible_while_the_session_runs_then_the_outcome() {
        let sessions = Sessions::default();
        let (release, gate) = mpsc::channel::<()>();
        let (seen_tx, seen) = mpsc::channel::<()>();
        assert!(sessions.start("vm-1", "1.0.1", move |on_event| {
            on_event("installed ms=6");
            on_event("soaking window_ms=60000");
            seen_tx.send(()).unwrap();
            gate.recv().unwrap();
            Ok(UpgradeReport {
                events: vec!["installed ms=6".to_string(), "soaking window_ms=60000".to_string()],
                outcome: Outcome::RolledBack("[crash_loop]".to_string()),
            })
        }));

        seen.recv().unwrap();
        let mid = sessions.get("vm-1").unwrap();
        assert_eq!(mid.status, SessionStatus::InProgress);
        assert_eq!(mid.events, vec!["installed ms=6", "soaking window_ms=60000"]);

        release.send(()).unwrap();
        let done = wait_for_done(&sessions, "vm-1");
        assert_eq!(done.status, SessionStatus::RolledBack("[crash_loop]".to_string()));
        assert_eq!(done.status.name(), "rolled_back");
        assert_eq!(done.target_vsn, "1.0.1");
        assert_eq!(done.events, vec!["installed ms=6", "soaking window_ms=60000"]);
    }

    #[test]
    fn a_second_session_for_the_same_vm_is_refused_while_one_runs() {
        let sessions = Sessions::default();
        let (release, gate) = mpsc::channel::<()>();
        assert!(sessions.start("vm-2", "1.0.1", move |_| {
            gate.recv().unwrap();
            Ok(UpgradeReport { events: vec![], outcome: Outcome::Permanent })
        }));
        assert!(!sessions.start("vm-2", "1.0.2", |_| unreachable!()));

        release.send(()).unwrap();
        wait_for_done(&sessions, "vm-2");
        // Finished: a new one may start.
        assert!(sessions.start("vm-2", "1.0.2", |_| {
            Ok(UpgradeReport { events: vec![], outcome: Outcome::Permanent })
        }));
    }

    #[test]
    fn a_lost_connection_is_its_own_status() {
        let sessions = Sessions::default();
        sessions.start("vm-3", "1.0.1", |_| Err(UpgradeError::ConnectionLost("closed after 2 event(s)".to_string())));
        let done = wait_for_done(&sessions, "vm-3");
        assert_eq!(done.status.name(), "lost");
        assert_eq!(done.status.detail(), "closed after 2 event(s)");
    }
}
