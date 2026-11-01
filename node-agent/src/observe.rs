//! Fetches runtime-health snapshots from a VM's own observe agent
//! (`control-plane/priv/guest_agent/gooey_observe_agent.erl`, running
//! inside the tenant release's BEAM node) over this node's local link to
//! that guest, for `GET /vms/:id/observe`.
//!
//! Same reasoning as `hotupgrade.rs`: the control plane has no route to a
//! guest, but this agent shares a host with every VM it starts, so it is
//! the one hop that can ask. The guest only ever *answers*: it samples on
//! its own timer into a small bounded buffer, and this module reads that
//! buffer by cursor. Nothing is pushed at the control plane unasked, so a
//! slow or absent reader costs the node nothing beyond the buffer.
//!
//! The wire protocol (line-based; the JSON bodies are one line each):
//!
//! ```text
//! -> SNAPSHOTS <since_seq> <max> <boot_ms>\n  snapshots with seq > since_seq
//! -> SAMPLE\n                            a fresh snapshot, taken now
//! <- OK count=<n> latest=<seq> oldest=<seq> boot=<ms> dropped=<n> skipped=<n>\n
//! <- <n lines: one JSON snapshot each, oldest first>
//! <- FAILED <reason>\n                   instead, when refused
//! ```
//!
//! The snapshots are passed through as JSON values, untouched: this agent
//! does not interpret them (the schema is the guest's and the control
//! plane's, docs/node-observability.md), it only bounds how much of them
//! it will read.

use serde_json::Value;
use std::fmt;
use std::io::{self, BufRead, BufReader, Write};
use std::net::TcpStream;
use std::time::Duration;

/// The most a single snapshot line may be before it is refused: the guest
/// caps its own snapshots (256 KiB by default, 4 MiB at most), so a longer
/// line is a bug or a hostile peer, not data.
const MAX_LINE_BYTES: usize = 5 * 1024 * 1024;

/// The most snapshots one request may ask for.
pub const MAX_BATCH: u32 = 10;

#[derive(Debug)]
pub enum ObserveError {
    /// Could not connect to, or talk to, the guest's observe agent - most
    /// likely it is not running (a VM booted before it existed, or one
    /// whose BEAM has not started yet).
    Io(io::Error),
    /// The guest answered with something that is not this protocol.
    Malformed(String),
    /// The guest refused: `FAILED <reason>`.
    Refused(String),
    /// The guest closed the connection part-way through its reply.
    ConnectionLost(String),
}

impl fmt::Display for ObserveError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            ObserveError::Io(e) => write!(f, "could not reach the guest's observe agent: {e}"),
            ObserveError::Malformed(what) => {
                write!(
                    f,
                    "the guest's observe agent sent an unrecognised reply: {what}"
                )
            }
            ObserveError::Refused(why) => write!(f, "the guest's observe agent refused: {why}"),
            ObserveError::ConnectionLost(why) => {
                write!(f, "the guest's observe agent hung up mid-reply: {why}")
            }
        }
    }
}

impl From<io::Error> for ObserveError {
    fn from(e: io::Error) -> Self {
        match e.kind() {
            io::ErrorKind::ConnectionReset
            | io::ErrorKind::ConnectionAborted
            | io::ErrorKind::BrokenPipe
            | io::ErrorKind::UnexpectedEof => ObserveError::ConnectionLost(e.to_string()),
            _ => ObserveError::Io(e),
        }
    }
}

/// What one request returned: the guest's buffer bookkeeping and the
/// snapshots themselves.
///
/// A reader detects trouble from these, not from this agent:
/// * a first snapshot `seq` greater than `since + 1` is a gap (the buffer
///   overflowed before it read), and `dropped` says how many were lost;
/// * a changed `boot_ms` is a restart of the node - its `seq` starts again.
#[derive(Debug, PartialEq)]
pub struct Batch {
    pub latest: u64,
    pub oldest: u64,
    pub boot_ms: u64,
    pub dropped: u64,
    pub skipped: u64,
    pub snapshots: Vec<Value>,
}

/// Snapshots newer than `since`, at most `max` (clamped to `MAX_BATCH`).
///
/// `boot_ms` is the boot time the reader last saw from this node (0 if it
/// has not seen one). A node that restarted since starts its `seq` over, and
/// a cursor from its previous life must not hide the new life's first
/// snapshots: when `boot_ms` is not the node's own, the guest ignores
/// `since` and returns what it has.
pub fn fetch(
    guest_ip: &str,
    port: u16,
    since: u64,
    max: u32,
    boot_ms: u64,
    timeout: Duration,
) -> Result<Batch, ObserveError> {
    let max = max.clamp(1, MAX_BATCH);
    exchange(
        guest_ip,
        port,
        &format!("SNAPSHOTS {since} {max} {boot_ms}\n"),
        timeout,
    )
}

/// A snapshot taken now (the guest also stores it).
pub fn sample_now(guest_ip: &str, port: u16, timeout: Duration) -> Result<Batch, ObserveError> {
    exchange(guest_ip, port, "SAMPLE\n", timeout)
}

fn exchange(
    guest_ip: &str,
    port: u16,
    request: &str,
    timeout: Duration,
) -> Result<Batch, ObserveError> {
    let mut stream = TcpStream::connect((guest_ip, port))?;
    stream.set_read_timeout(Some(timeout))?;
    stream.set_write_timeout(Some(timeout))?;
    stream.write_all(request.as_bytes())?;
    let mut reader = BufReader::new(stream);

    let header = read_line(&mut reader)?
        .ok_or_else(|| ObserveError::ConnectionLost("closed before a reply".to_string()))?;
    if let Some(reason) = header.strip_prefix("FAILED ") {
        return Err(ObserveError::Refused(reason.to_string()));
    }
    let fields = parse_header(&header)?;

    let mut snapshots = Vec::with_capacity(fields.count);
    for i in 0..fields.count {
        let line = read_line(&mut reader)?.ok_or_else(|| {
            ObserveError::ConnectionLost(format!(
                "closed after {i} of {} snapshot(s)",
                fields.count
            ))
        })?;
        let value: Value = serde_json::from_str(&line)
            .map_err(|e| ObserveError::Malformed(format!("snapshot {i} is not JSON: {e}")))?;
        snapshots.push(value);
    }

    Ok(Batch {
        latest: fields.latest,
        oldest: fields.oldest,
        boot_ms: fields.boot_ms,
        dropped: fields.dropped,
        skipped: fields.skipped,
        snapshots,
    })
}

struct Header {
    count: usize,
    latest: u64,
    oldest: u64,
    boot_ms: u64,
    dropped: u64,
    skipped: u64,
}

fn parse_header(line: &str) -> Result<Header, ObserveError> {
    let malformed = || ObserveError::Malformed(line.chars().take(200).collect());
    let fields = line.strip_prefix("OK ").ok_or_else(malformed)?;
    let field = |name: &str| -> Result<u64, ObserveError> {
        fields
            .split(' ')
            .find_map(|kv| kv.strip_prefix(&format!("{name}=")))
            .and_then(|v| v.parse().ok())
            .ok_or_else(malformed)
    };
    let count = field("count")? as usize;
    if count > MAX_BATCH as usize {
        return Err(ObserveError::Malformed(format!(
            "reply announces {count} snapshots, more than the {MAX_BATCH} that can be asked for"
        )));
    }
    Ok(Header {
        count,
        latest: field("latest")?,
        oldest: field("oldest")?,
        boot_ms: field("boot")?,
        dropped: field("dropped")?,
        skipped: field("skipped")?,
    })
}

/// One line without its newline, `None` at a clean end of stream. A line
/// longer than `MAX_LINE_BYTES` is an error, not an allocation.
fn read_line(reader: &mut BufReader<TcpStream>) -> Result<Option<String>, ObserveError> {
    let mut bytes = Vec::new();
    loop {
        let available = reader.fill_buf()?;
        if available.is_empty() {
            return if bytes.is_empty() {
                Ok(None)
            } else {
                Err(ObserveError::ConnectionLost("closed mid-line".to_string()))
            };
        }
        match available.iter().position(|b| *b == b'\n') {
            Some(i) => {
                bytes.extend_from_slice(&available[..i]);
                reader.consume(i + 1);
                break;
            }
            None => {
                let n = available.len();
                bytes.extend_from_slice(available);
                reader.consume(n);
            }
        }
        if bytes.len() > MAX_LINE_BYTES {
            return Err(ObserveError::Malformed(format!(
                "a line longer than {MAX_LINE_BYTES} bytes"
            )));
        }
    }
    if bytes.len() > MAX_LINE_BYTES {
        return Err(ObserveError::Malformed(format!(
            "a line longer than {MAX_LINE_BYTES} bytes"
        )));
    }
    Ok(Some(String::from_utf8_lossy(&bytes).trim_end().to_string()))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Read;
    use std::net::TcpListener;
    use std::thread;

    const T: Duration = Duration::from_secs(5);

    /// A fake guest agent that reads one request line, records it, and
    /// sends `reply`. Returns the port and what it received.
    fn fake_guest(reply: Vec<u8>) -> (u16, thread::JoinHandle<String>) {
        let listener = TcpListener::bind(("127.0.0.1", 0)).unwrap();
        let port = listener.local_addr().unwrap().port();
        let handle = thread::spawn(move || {
            let (mut conn, _) = listener.accept().unwrap();
            let mut request = Vec::new();
            let mut byte = [0u8; 1];
            while conn.read(&mut byte).unwrap() == 1 {
                request.push(byte[0]);
                if byte[0] == b'\n' {
                    break;
                }
            }
            conn.write_all(&reply).unwrap();
            String::from_utf8(request).unwrap()
        });
        (port, handle)
    }

    #[test]
    fn a_batch_of_snapshots_is_read_with_the_guests_bookkeeping() {
        let reply = b"OK count=2 latest=9 oldest=4 boot=1700000000000 dropped=3 skipped=1\n\
            {\"seq\":8,\"process_count\":41}\n{\"seq\":9,\"process_count\":42}\n"
            .to_vec();
        let (port, guest) = fake_guest(reply);
        let batch = fetch("127.0.0.1", port, 7, 5, 1_700_000_000_000, T).unwrap();
        assert_eq!(guest.join().unwrap(), "SNAPSHOTS 7 5 1700000000000\n");
        assert_eq!(batch.latest, 9);
        assert_eq!(batch.oldest, 4);
        assert_eq!(batch.boot_ms, 1_700_000_000_000);
        assert_eq!(batch.dropped, 3);
        assert_eq!(batch.skipped, 1);
        assert_eq!(batch.snapshots.len(), 2);
        assert_eq!(batch.snapshots[0]["seq"], 8);
        assert_eq!(batch.snapshots[1]["process_count"], 42);
    }

    #[test]
    fn a_caught_up_reader_gets_an_empty_batch() {
        let (port, _guest) =
            fake_guest(b"OK count=0 latest=9 oldest=4 boot=1 dropped=0 skipped=0\n".to_vec());
        let batch = fetch("127.0.0.1", port, 9, 5, 1, T).unwrap();
        assert!(batch.snapshots.is_empty());
        assert_eq!(batch.latest, 9);
    }

    #[test]
    fn max_is_clamped_to_what_one_request_may_ask_for() {
        let (port, guest) =
            fake_guest(b"OK count=0 latest=0 oldest=0 boot=1 dropped=0 skipped=0\n".to_vec());
        fetch("127.0.0.1", port, 0, 10_000, 0, T).unwrap();
        assert_eq!(
            guest.join().unwrap(),
            format!("SNAPSHOTS 0 {MAX_BATCH} 0\n")
        );
    }

    #[test]
    fn sample_now_asks_for_a_fresh_snapshot() {
        let (port, guest) = fake_guest(
            b"OK count=1 latest=3 oldest=1 boot=1 dropped=0 skipped=0\n{\"seq\":3}\n".to_vec(),
        );
        let batch = sample_now("127.0.0.1", port, T).unwrap();
        assert_eq!(guest.join().unwrap(), "SAMPLE\n");
        assert_eq!(batch.snapshots[0]["seq"], 3);
    }

    #[test]
    fn a_refusal_is_reported_as_one() {
        let (port, _g) = fake_guest(b"FAILED unknown command\n".to_vec());
        match fetch("127.0.0.1", port, 0, 5, 0, T) {
            Err(ObserveError::Refused(why)) => assert_eq!(why, "unknown command"),
            other => panic!("expected a refusal, got {other:?}"),
        }
    }

    #[test]
    fn a_reply_that_is_not_the_protocol_is_malformed() {
        let (port, _g) = fake_guest(b"HTTP/1.1 200 OK\n".to_vec());
        assert!(matches!(
            fetch("127.0.0.1", port, 0, 5, 0, T),
            Err(ObserveError::Malformed(_))
        ));
    }

    #[test]
    fn a_header_announcing_more_than_may_be_asked_for_is_refused() {
        let (port, _g) =
            fake_guest(b"OK count=5000 latest=1 oldest=1 boot=1 dropped=0 skipped=0\n".to_vec());
        assert!(matches!(
            fetch("127.0.0.1", port, 0, 5, 0, T),
            Err(ObserveError::Malformed(_))
        ));
    }

    #[test]
    fn a_snapshot_that_is_not_json_is_malformed() {
        let (port, _g) = fake_guest(
            b"OK count=1 latest=1 oldest=1 boot=1 dropped=0 skipped=0\nnot json\n".to_vec(),
        );
        assert!(matches!(
            fetch("127.0.0.1", port, 0, 5, 0, T),
            Err(ObserveError::Malformed(_))
        ));
    }

    #[test]
    fn a_guest_that_hangs_up_mid_reply_is_a_lost_connection() {
        let (port, _g) = fake_guest(
            b"OK count=2 latest=2 oldest=1 boot=1 dropped=0 skipped=0\n{\"seq\":1}\n".to_vec(),
        );
        assert!(matches!(
            fetch("127.0.0.1", port, 0, 5, 0, T),
            Err(ObserveError::ConnectionLost(_))
        ));
    }

    #[test]
    fn an_absent_agent_is_an_io_error() {
        // Bind and drop to get a port nothing listens on.
        let port = TcpListener::bind(("127.0.0.1", 0))
            .unwrap()
            .local_addr()
            .unwrap()
            .port();
        assert!(matches!(
            fetch("127.0.0.1", port, 0, 5, 0, T),
            Err(ObserveError::Io(_))
        ));
    }

    #[test]
    fn an_oversized_line_is_refused_not_buffered() {
        let mut reply = b"OK count=1 latest=1 oldest=1 boot=1 dropped=0 skipped=0\n".to_vec();
        reply.extend(std::iter::repeat_n(b'x', MAX_LINE_BYTES + 4096));
        reply.push(b'\n');
        let (port, _g) = fake_guest(reply);
        assert!(matches!(
            fetch("127.0.0.1", port, 0, 5, 0, T),
            Err(ObserveError::Malformed(_))
        ));
    }
}
