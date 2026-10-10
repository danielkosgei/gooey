//! Relays a hot-upgrade package to a VM's own guest agent
//! (`control-plane/priv/guest_agent/gooey_upgrade_agent.erl`, running
//! inside the tenant release's own BEAM node) over this node's local
//! link to that guest.
//!
//! **Why this exists on node-agent at all, not control-plane**: the
//! guest is only reachable on its own point-to-point IP
//! (`network::tap_addresses`'s `guest_ip`), which is local to *this*
//! host - the same "node-agent stays Rust, talks HTTP, never joins
//! distributed Erlang" story `api.rs`'s own module doc already tells,
//! one hop further: control-plane can't reach a guest directly (no
//! WireGuard `AllowedIPs` route to it - see `network.rs`'s own "known
//! gap" comment), but node-agent, sharing a host with every VM it
//! starts, always can. `control_plane/deploy/node_agent_client.gleam`'s
//! `hot_upgrade` is the control-plane-side caller this exists to serve.
//!
//! The wire protocol (deliberately not HTTP or JSON - the guest agent
//! is a small, dependency-free Erlang module with no HTTP/JSON library
//! of its own, matching this agent's own "no deps beyond what's
//! strictly needed" philosophy - see `http.rs`'s own doc comment on
//! why hand-rolled HTTP was fine there but a *second*, guest-side HTTP
//! implementation wasn't worth it here):
//!
//! ```text
//! -> HOTUPGRADE <release_name> <current_vsn> <new_vsn> <package_len>\n
//! -> <package_len bytes: a gzip tar>
//! <- EVENT <phase> <detail>\n   (zero or more, as the upgrade progresses)
//! <- OK <new_vsn>\n             (health gate passed, made permanent) or
//! <- ROLLEDBACK <reasons>\n     (health gate failed, previous release restored) or
//! <- FAILED <reason>\n          (refused, or needs a restart/cold redeploy)
//!
//! -> DOWNGRADE <release_name> <current_vsn> <target_vsn>\n
//! <- the same EVENT stream and final line (`OK <target_vsn>` on success)
//!
//! -> STATUS\n
//! <- STATUS current=<vsn> permanent=<vsn> busy=<bool> last=<vsn>:<outcome>\n
//! ```
//!
//! A connection that closes before the final line means the guest went
//! away mid-upgrade (e.g. the node halted) - `UpgradeError::ConnectionLost`,
//! which the control plane handles by checking the VM and, if needed,
//! restarting it on the release that is still permanent.
//!
//! One request, one event stream ending in a final line, connection
//! closed - matching `http.rs`'s own "no keep-alive" simplicity, and
//! `gooey_upgrade_agent.erl`'s own one-shot accept-loop-per-connection
//! shape. The events are how the control plane records *what happened*
//! (pre-flight, suspend, install, health window, rollback, with
//! timings), not just how it ended.

use std::fmt;
use std::io::{self, Read, Write};
use std::net::TcpStream;
use std::time::Duration;

#[derive(Debug)]
pub enum UpgradeError {
    Io(io::Error),
    /// The guest replied with something that isn't a stream of
    /// `EVENT ...` lines ending in `OK`/`ROLLEDBACK`/`FAILED` at all - a
    /// protocol mismatch, not a `release_handler` outcome.
    MalformedReply(String),
    /// The guest closed or reset the connection before its final line -
    /// the node went away mid-upgrade.
    ConnectionLost(String),
}

impl fmt::Display for UpgradeError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            UpgradeError::Io(e) => write!(f, "I/O error talking to guest agent: {e}"),
            UpgradeError::MalformedReply(line) => {
                write!(f, "guest agent sent an unrecognised reply: {line}")
            }
            UpgradeError::ConnectionLost(why) => {
                write!(f, "guest agent connection lost before a final reply: {why}")
            }
        }
    }
}

impl From<io::Error> for UpgradeError {
    fn from(e: io::Error) -> Self {
        match e.kind() {
            io::ErrorKind::ConnectionReset
            | io::ErrorKind::ConnectionAborted
            | io::ErrorKind::BrokenPipe
            | io::ErrorKind::UnexpectedEof => UpgradeError::ConnectionLost(e.to_string()),
            _ => UpgradeError::Io(e),
        }
    }
}

pub struct UpgradeRequest<'a> {
    pub release_name: &'a str,
    pub current_vsn: &'a str,
    pub new_vsn: String,
    pub package: &'a [u8],
}

/// How an upgrade attempt ended, per the guest agent's final line.
#[derive(Debug, PartialEq, Eq)]
pub enum Outcome {
    /// `OK <vsn>` - installed, health gate passed, made permanent.
    Permanent,
    /// `ROLLEDBACK <reasons>` - installed, but the health gate failed
    /// and the previous release was restored (the node is healthy and
    /// running the old release again).
    RolledBack(String),
    /// `FAILED <reason>` - refused before changing anything (pre-flight
    /// abort, soft-purge refusal), or something went wrong that needs a
    /// cold redeploy (`needs_cold_redeploy` appears in the reason).
    Failed(String),
}

/// Every `EVENT <phase> <detail>` line the guest sent as the upgrade
/// progressed (pre-flight, suspend, install, health window, rollback ...,
/// each with its own timing), plus the final outcome. Forwarded whole to
/// the control plane, which stores each event.
#[derive(Debug)]
pub struct UpgradeReport {
    pub events: Vec<String>,
    pub outcome: Outcome,
}

/// Connects to `guest_ip:port` (the guest's own agent - see this
/// module's own doc comment on why node-agent, not control-plane, is
/// the one making this connection), sends the header line and package
/// bytes back to back in one write (TCP has no message boundaries of
/// its own; the guest agent's own `{packet, line}` framing on its side
/// is what actually delimits the header from the raw bytes that
/// follow), then reads lines until the guest's final `OK`/`ROLLEDBACK`/
/// `FAILED` line, handing each `EVENT` to `on_event` as it arrives.
/// `timeout` is per read, not per upgrade: the guest emits an event at
/// every phase, so it only has to outlast the longest silent phase (the
/// soak window).
pub fn send_upgrade(
    guest_ip: &str,
    port: u16,
    request: &UpgradeRequest,
    timeout: Duration,
    on_event: &mut dyn FnMut(&str),
) -> Result<UpgradeReport, UpgradeError> {
    let header = format!(
        "HOTUPGRADE {} {} {} {}\n",
        request.release_name,
        request.current_vsn,
        request.new_vsn,
        request.package.len()
    );
    exchange(guest_ip, port, &header, request.package, timeout, on_event)
}

/// Rolls a release that was already made permanent back to `target_vsn`
/// (see the module doc comment). Same reply stream as `send_upgrade`.
pub fn send_downgrade(
    guest_ip: &str,
    port: u16,
    release_name: &str,
    current_vsn: &str,
    target_vsn: &str,
    timeout: Duration,
    on_event: &mut dyn FnMut(&str),
) -> Result<UpgradeReport, UpgradeError> {
    let header = format!("DOWNGRADE {release_name} {current_vsn} {target_vsn}\n");
    exchange(guest_ip, port, &header, &[], timeout, on_event)
}

fn exchange(
    guest_ip: &str,
    port: u16,
    header: &str,
    body: &[u8],
    timeout: Duration,
    on_event: &mut dyn FnMut(&str),
) -> Result<UpgradeReport, UpgradeError> {
    let mut stream = TcpStream::connect((guest_ip, port))?;
    stream.set_read_timeout(Some(timeout))?;
    stream.set_write_timeout(Some(timeout))?;
    stream.write_all(header.as_bytes())?;
    stream.write_all(body)?;

    let mut events = Vec::new();
    loop {
        let line = match read_line(&mut stream)? {
            Some(line) => line,
            None => {
                return Err(UpgradeError::ConnectionLost(format!(
                    "closed after {} event(s)",
                    events.len()
                )));
            }
        };
        if let Some(event) = line.strip_prefix("EVENT ") {
            on_event(event);
            events.push(event.to_string());
            continue;
        }
        return parse_final(events, &line);
    }
}

/// What `STATUS` reports - see the module doc comment.
#[derive(Debug, PartialEq, Eq)]
pub struct GuestStatus {
    pub current: String,
    pub permanent: String,
    pub busy: bool,
    pub last: String,
}

pub fn query_status(guest_ip: &str, port: u16, timeout: Duration) -> Result<GuestStatus, UpgradeError> {
    let mut stream = TcpStream::connect((guest_ip, port))?;
    stream.set_read_timeout(Some(timeout))?;
    stream.write_all(b"STATUS\n")?;
    let line = read_line(&mut stream)?
        .ok_or_else(|| UpgradeError::ConnectionLost("closed before STATUS reply".to_string()))?;
    parse_status(&line)
}

fn parse_status(line: &str) -> Result<GuestStatus, UpgradeError> {
    let fields = line
        .strip_prefix("STATUS ")
        .ok_or_else(|| UpgradeError::MalformedReply(line.to_string()))?;
    let field = |name: &str| {
        fields
            .split(' ')
            .find_map(|kv| kv.strip_prefix(&format!("{name}=")))
            .map(str::to_string)
            .ok_or_else(|| UpgradeError::MalformedReply(line.to_string()))
    };
    Ok(GuestStatus {
        current: field("current")?,
        permanent: field("permanent")?,
        busy: field("busy")? == "true",
        last: field("last")?,
    })
}

/// `None` when the peer closed the connection before sending anything
/// more.
fn read_line(stream: &mut TcpStream) -> io::Result<Option<String>> {
    let mut bytes = Vec::new();
    let mut byte = [0u8; 1];
    loop {
        match stream.read(&mut byte) {
            Ok(0) if bytes.is_empty() => return Ok(None),
            Ok(0) => break,
            Ok(_) => {
                if byte[0] == b'\n' {
                    break;
                }
                bytes.push(byte[0]);
            }
            Err(e) => return Err(e),
        }
    }
    Ok(Some(String::from_utf8_lossy(&bytes).trim().to_string()))
}

fn parse_final(events: Vec<String>, line: &str) -> Result<UpgradeReport, UpgradeError> {
    let outcome = if line.starts_with("OK ") {
        Outcome::Permanent
    } else if let Some(reasons) = line.strip_prefix("ROLLEDBACK ") {
        Outcome::RolledBack(reasons.to_string())
    } else if let Some(reason) = line.strip_prefix("FAILED ") {
        Outcome::Failed(reason.to_string())
    } else {
        return Err(UpgradeError::MalformedReply(line.to_string()));
    };
    Ok(UpgradeReport { events, outcome })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::TcpListener;
    use std::thread;

    // Reads whatever the peer sends until there's a quiet gap (nothing
    // new for `quiet_for`) - **not** "until a short read", which a
    // real client's two separate `write_all` calls (header, then
    // package bytes) can easily split across two TCP reads even on
    // loopback, making a short-read-means-done heuristic genuinely
    // flaky (found for real: this file's own tests intermittently
    // failed on exactly that assumption before switching to this).
    // The client here always writes and then blocks reading a reply,
    // so it never closes its own write side - EOF is not a signal this
    // can wait for either.
    fn read_until_quiet(conn: &mut TcpStream, quiet_for: Duration) -> Vec<u8> {
        conn.set_read_timeout(Some(quiet_for)).unwrap();
        let mut buf = Vec::new();
        let mut chunk = [0u8; 4096];
        loop {
            match conn.read(&mut chunk) {
                Ok(0) => break,
                Ok(n) => buf.extend_from_slice(&chunk[..n]),
                Err(e)
                    if e.kind() == std::io::ErrorKind::WouldBlock
                        || e.kind() == std::io::ErrorKind::TimedOut =>
                {
                    if !buf.is_empty() {
                        break;
                    }
                }
                Err(_) => break,
            }
        }
        buf
    }

    // Returns the port to connect to and a `JoinHandle` for what the
    // fake guest agent received - **not** already joined: `accept()`
    // blocks until a client actually connects, so the caller must
    // start its own client (`send_upgrade`) before joining this, or
    // every caller would deadlock waiting on itself.
    fn respond(
        listener: TcpListener,
        reply: &'static str,
    ) -> (u16, thread::JoinHandle<String>) {
        let addr = listener.local_addr().unwrap();
        let handle = thread::spawn(move || {
            let (mut conn, _) = listener.accept().unwrap();
            let buf = read_until_quiet(&mut conn, Duration::from_millis(300));
            conn.write_all(reply.as_bytes()).unwrap();
            String::from_utf8_lossy(&buf).to_string()
        });
        (addr.port(), handle)
    }

    #[test]
    fn a_permanent_install_reports_ok() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let handle = thread::spawn(move || {
            let (mut conn, _) = listener.accept().unwrap();
            let buf = read_until_quiet(&mut conn, Duration::from_millis(300));
            conn.write_all(b"OK 1.0.1\n").unwrap();
            buf
        });

        let request = UpgradeRequest {
            release_name: "myapp",
            current_vsn: "1.0.0",
            new_vsn: "1.0.1".to_string(),
            package: b"fake-tar-bytes",
        };
        let result = send_upgrade("127.0.0.1", port, &request, Duration::from_secs(5), &mut |_| {});
        let report = result.unwrap();
        assert_eq!(report.outcome, Outcome::Permanent);
        assert!(report.events.is_empty());

        let sent = handle.join().unwrap();
        let sent_str = String::from_utf8_lossy(&sent);
        assert!(sent_str.starts_with("HOTUPGRADE myapp 1.0.0 1.0.1 14\n"));
        assert!(sent_str.ends_with("fake-tar-bytes"));
    }

    #[test]
    fn a_rejected_install_carries_the_guest_agents_own_reason() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let (port, handle) = respond(listener, "FAILED install_release_failed\n");

        let request = UpgradeRequest {
            release_name: "myapp",
            current_vsn: "1.0.0",
            new_vsn: "1.0.1".to_string(),
            package: b"x",
        };
        let result = send_upgrade("127.0.0.1", port, &request, Duration::from_secs(5), &mut |_| {});
        let report = result.unwrap();
        assert_eq!(
            report.outcome,
            Outcome::Failed("install_release_failed".to_string())
        );
        handle.join().unwrap();
    }

    #[test]
    fn events_are_collected_in_order_up_to_the_final_line() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let (port, handle) = respond(
            listener,
            "EVENT started from=1.0.0 to=1.0.1\nEVENT installed ms=6\nEVENT health_failed [{abnormal_exits,5}]\nROLLEDBACK [{abnormal_exits,5}]\n",
        );

        let request = UpgradeRequest {
            release_name: "myapp",
            current_vsn: "1.0.0",
            new_vsn: "1.0.1".to_string(),
            package: b"x",
        };
        let mut seen = Vec::new();
        let report = send_upgrade("127.0.0.1", port, &request, Duration::from_secs(5), &mut |e| {
            seen.push(e.to_string())
        })
        .unwrap();
        // Handed over one by one as they arrive, as well as collected.
        assert_eq!(seen, report.events);
        assert_eq!(
            report.events,
            vec![
                "started from=1.0.0 to=1.0.1",
                "installed ms=6",
                "health_failed [{abnormal_exits,5}]"
            ]
        );
        assert_eq!(
            report.outcome,
            Outcome::RolledBack("[{abnormal_exits,5}]".to_string())
        );
        handle.join().unwrap();
    }

    #[test]
    fn an_unreachable_guest_is_an_io_error() {
        // Port 0 as a *destination* never accepts a real connection -
        // connect fails immediately, no listener needed.
        let request = UpgradeRequest {
            release_name: "myapp",
            current_vsn: "1.0.0",
            new_vsn: "1.0.1".to_string(),
            package: b"x",
        };
        let result = send_upgrade("127.0.0.1", 0, &request, Duration::from_secs(2), &mut |_| {});
        assert!(matches!(result, Err(UpgradeError::Io(_))));
    }

    #[test]
    fn a_malformed_reply_is_a_protocol_error_not_an_upgrade_outcome() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let (port, handle) = respond(listener, "nonsense\n");

        let request = UpgradeRequest {
            release_name: "myapp",
            current_vsn: "1.0.0",
            new_vsn: "1.0.1".to_string(),
            package: b"x",
        };
        let result = send_upgrade("127.0.0.1", port, &request, Duration::from_secs(5), &mut |_| {});
        assert!(matches!(result, Err(UpgradeError::MalformedReply(_))));
        handle.join().unwrap();
    }

    #[test]
    fn a_connection_closed_before_the_final_line_is_lost_not_malformed() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        // The node halts after the install: events, then the socket closes.
        let (port, handle) = respond(listener, "EVENT installed ms=6
EVENT soaking window_ms=60000
");

        let request = UpgradeRequest {
            release_name: "myapp",
            current_vsn: "1.0.0",
            new_vsn: "1.0.1".to_string(),
            package: b"x",
        };
        let mut seen = Vec::new();
        let result = send_upgrade("127.0.0.1", port, &request, Duration::from_secs(5), &mut |e| {
            seen.push(e.to_string())
        });
        assert!(matches!(result, Err(UpgradeError::ConnectionLost(_))));
        assert_eq!(seen, vec!["installed ms=6", "soaking window_ms=60000"]);
        handle.join().unwrap();
    }

    #[test]
    fn a_downgrade_sends_its_own_request_and_reads_the_same_stream() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let (port, handle) = respond(listener, "EVENT downgrade_started from=1.0.1 to=1.0.0
OK 1.0.0
");

        let report = send_downgrade("127.0.0.1", port, "myapp", "1.0.1", "1.0.0", Duration::from_secs(5), &mut |_| {})
            .unwrap();
        assert_eq!(report.outcome, Outcome::Permanent);
        assert_eq!(report.events, vec!["downgrade_started from=1.0.1 to=1.0.0"]);
        assert_eq!(handle.join().unwrap(), "DOWNGRADE myapp 1.0.1 1.0.0
");
    }

    #[test]
    fn status_is_parsed_into_its_fields() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let (port, handle) = respond(
            listener,
            "STATUS current=1.0.0 permanent=1.0.0 busy=false last=1.0.1:rolled_back
",
        );

        let status = query_status("127.0.0.1", port, Duration::from_secs(5)).unwrap();
        assert_eq!(
            status,
            GuestStatus {
                current: "1.0.0".to_string(),
                permanent: "1.0.0".to_string(),
                busy: false,
                last: "1.0.1:rolled_back".to_string(),
            }
        );
        assert_eq!(handle.join().unwrap(), "STATUS
");
    }
}
