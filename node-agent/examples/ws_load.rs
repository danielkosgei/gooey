//! WebSocket load client for `verify-hot-upgrade.sh`: holds N real
//! connections open against the fixture app running in a real VM
//! (`control-plane/test-fixtures/ws_app`) while hot upgrades happen, and
//! reports every disconnect and every counter gap.
//!
//! Each connection sends `msg` in a loop; the server replies `<n>|<tag>`,
//! where `n` is a per-connection counter held in the server process's
//! state and `tag` names the code version that answered. A connection
//! whose counter doesn't continue exactly (`gap`) lost its state; one that
//! drops (`disconnect`) lost its socket. Both must stay at zero.
//!
//! Std only (no WebSocket crate): single-frame text/close/ping/pong is all
//! the fixture speaks.
//!
//! usage: ws_load <host:port> <connections> <stop_file> <report_file> [interval_ms]
//!
//! Writes `<report_file>.ready` once every connection is up (or has given
//! up), then runs until `<stop_file>` exists, closes cleanly, and writes
//! `<report_file>` as `key=value` lines.

use std::collections::BTreeSet;
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{SocketAddr, TcpStream, ToSocketAddrs};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

const CONNECT_DEADLINE: Duration = Duration::from_secs(60);
const REPLY_TIMEOUT: Duration = Duration::from_secs(20);
const MAX_REASONS: usize = 20;

#[derive(Default)]
struct Stats {
    connected: AtomicU64,
    connect_failures: AtomicU64,
    disconnects: AtomicU64,
    gaps: AtomicU64,
    messages: AtomicU64,
    tags: Mutex<BTreeSet<String>>,
    reasons: Mutex<Vec<String>>,
}

impl Stats {
    fn note(&self, reason: String) {
        let mut reasons = self.reasons.lock().unwrap();
        if reasons.len() < MAX_REASONS {
            reasons.push(reason);
        }
    }
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    if args.len() < 5 {
        eprintln!(
            "usage: ws_load <host:port> <connections> <stop_file> <report_file> [interval_ms]"
        );
        std::process::exit(2);
    }
    let addr: SocketAddr = args[1]
        .to_socket_addrs()
        .expect("resolve address")
        .next()
        .expect("address");
    let connections: u64 = args[2].parse().expect("connections");
    let stop_file = PathBuf::from(&args[3]);
    let report_file = PathBuf::from(&args[4]);
    let interval = Duration::from_millis(
        args.get(5)
            .map(|s| s.parse().expect("interval_ms"))
            .unwrap_or(200),
    );

    let stats = Arc::new(Stats::default());
    let mut handles = Vec::new();
    for i in 0..connections {
        let stats = Arc::clone(&stats);
        let stop_file = stop_file.clone();
        handles.push(
            thread::Builder::new()
                .stack_size(256 * 1024)
                .spawn(move || run_connection(i, addr, &stop_file, interval, &stats))
                .expect("spawn connection thread"),
        );
        // Stagger connects so the guest's accept loop isn't hit all at once.
        thread::sleep(Duration::from_millis(2));
    }

    let started = Instant::now();
    while stats.connected.load(Ordering::SeqCst) + stats.connect_failures.load(Ordering::SeqCst)
        < connections
        && started.elapsed() < CONNECT_DEADLINE + Duration::from_secs(5)
    {
        thread::sleep(Duration::from_millis(50));
    }
    write_report(&with_suffix(&report_file, ".ready"), &stats);

    for handle in handles {
        let _ = handle.join();
    }
    write_report(&report_file, &stats);
}

fn run_connection(id: u64, addr: SocketAddr, stop_file: &Path, interval: Duration, stats: &Stats) {
    let stream = match connect(addr) {
        Ok(s) => s,
        Err(e) => {
            stats.connect_failures.fetch_add(1, Ordering::SeqCst);
            stats.note(format!("conn {id}: connect: {e}"));
            return;
        }
    };
    let mut writer = stream.try_clone().expect("clone stream");
    let mut reader = BufReader::new(stream);
    if let Err(e) = handshake(&mut writer, &mut reader, addr) {
        stats.connect_failures.fetch_add(1, Ordering::SeqCst);
        stats.note(format!("conn {id}: handshake: {e}"));
        return;
    }
    stats.connected.fetch_add(1, Ordering::SeqCst);

    let mut last: u64 = 0;
    let mut mask_seed = (id as u32).wrapping_mul(2_654_435_761) | 1;
    loop {
        if stop_file.exists() {
            let _ = write_frame(&mut writer, 0x8, b"", &mut mask_seed);
            return;
        }
        if let Err(e) = write_frame(&mut writer, 0x1, b"msg", &mut mask_seed) {
            stats.disconnects.fetch_add(1, Ordering::SeqCst);
            stats.note(format!("conn {id}: send: {e}"));
            return;
        }
        match read_text(&mut reader, &mut writer, &mut mask_seed) {
            Ok(reply) => {
                let (n, tag) = match reply.split_once('|') {
                    Some((n, tag)) => (n.parse::<u64>().unwrap_or(0), tag.to_string()),
                    None => (0, reply.clone()),
                };
                if n != last + 1 {
                    stats.gaps.fetch_add(1, Ordering::SeqCst);
                    stats.note(format!(
                        "conn {id}: gap: expected {} got {reply:?}",
                        last + 1
                    ));
                }
                last = n;
                stats.messages.fetch_add(1, Ordering::SeqCst);
                stats.tags.lock().unwrap().insert(tag);
            }
            Err(e) => {
                stats.disconnects.fetch_add(1, Ordering::SeqCst);
                stats.note(format!("conn {id}: after {last} messages: {e}"));
                return;
            }
        }
        thread::sleep(interval);
    }
}

fn connect(addr: SocketAddr) -> std::io::Result<TcpStream> {
    let started = Instant::now();
    loop {
        match TcpStream::connect_timeout(&addr, Duration::from_secs(2)) {
            Ok(s) => {
                s.set_read_timeout(Some(REPLY_TIMEOUT))?;
                s.set_nodelay(true)?;
                return Ok(s);
            }
            Err(_) if started.elapsed() < CONNECT_DEADLINE => {
                thread::sleep(Duration::from_millis(250));
            }
            Err(e) => return Err(e),
        }
    }
}

fn handshake(
    writer: &mut TcpStream,
    reader: &mut BufReader<TcpStream>,
    addr: SocketAddr,
) -> std::io::Result<()> {
    write!(
        writer,
        "GET / HTTP/1.1\r\nHost: {addr}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\
         Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"
    )?;
    let mut status = String::new();
    reader.read_line(&mut status)?;
    if !status.starts_with("HTTP/1.1 101") {
        return Err(std::io::Error::other(format!(
            "unexpected status line {status:?}"
        )));
    }
    loop {
        let mut line = String::new();
        if reader.read_line(&mut line)? == 0 {
            return Err(std::io::Error::other("connection closed during handshake"));
        }
        if line == "\r\n" {
            return Ok(());
        }
    }
}

/// Reads frames until a text frame arrives, answering pings on the way.
fn read_text(
    reader: &mut BufReader<TcpStream>,
    writer: &mut TcpStream,
    seed: &mut u32,
) -> std::io::Result<String> {
    loop {
        let (opcode, payload) = read_frame(reader)?;
        match opcode {
            0x1 => return Ok(String::from_utf8_lossy(&payload).into_owned()),
            0x8 => return Err(std::io::Error::other("server sent close")),
            0x9 => write_frame(writer, 0xA, &payload, seed)?,
            _ => {}
        }
    }
}

fn read_frame(reader: &mut BufReader<TcpStream>) -> std::io::Result<(u8, Vec<u8>)> {
    let mut header = [0u8; 2];
    reader.read_exact(&mut header)?;
    let opcode = header[0] & 0x0F;
    let masked = header[1] & 0x80 != 0;
    let len = match header[1] & 0x7F {
        126 => {
            let mut ext = [0u8; 2];
            reader.read_exact(&mut ext)?;
            u16::from_be_bytes(ext) as usize
        }
        127 => {
            let mut ext = [0u8; 8];
            reader.read_exact(&mut ext)?;
            u64::from_be_bytes(ext) as usize
        }
        n => n as usize,
    };
    let mut key = [0u8; 4];
    if masked {
        reader.read_exact(&mut key)?;
    }
    let mut payload = vec![0u8; len];
    reader.read_exact(&mut payload)?;
    if masked {
        for (i, b) in payload.iter_mut().enumerate() {
            *b ^= key[i % 4];
        }
    }
    Ok((opcode, payload))
}

/// Client frames must be masked (RFC 6455 5.3); the key only has to vary,
/// not be secret, for a test client.
fn write_frame(
    writer: &mut TcpStream,
    opcode: u8,
    payload: &[u8],
    seed: &mut u32,
) -> std::io::Result<()> {
    *seed ^= *seed << 13;
    *seed ^= *seed >> 17;
    *seed ^= *seed << 5;
    let key = seed.to_be_bytes();
    let mut frame = vec![0x80 | opcode];
    if payload.len() < 126 {
        frame.push(0x80 | payload.len() as u8);
    } else {
        frame.push(0x80 | 126);
        frame.extend_from_slice(&(payload.len() as u16).to_be_bytes());
    }
    frame.extend_from_slice(&key);
    frame.extend(payload.iter().enumerate().map(|(i, b)| b ^ key[i % 4]));
    writer.write_all(&frame)
}

fn write_report(path: &Path, stats: &Stats) {
    let tags: Vec<String> = stats.tags.lock().unwrap().iter().cloned().collect();
    let reasons = stats.reasons.lock().unwrap().join(" ; ");
    let report = format!(
        "connected={}\nconnect_failures={}\ndisconnects={}\ngaps={}\nmessages={}\ntags={}\nreasons={}\n",
        stats.connected.load(Ordering::SeqCst),
        stats.connect_failures.load(Ordering::SeqCst),
        stats.disconnects.load(Ordering::SeqCst),
        stats.gaps.load(Ordering::SeqCst),
        stats.messages.load(Ordering::SeqCst),
        tags.join(","),
        reasons,
    );
    let tmp = with_suffix(path, ".tmp");
    std::fs::write(&tmp, report).expect("write report");
    std::fs::rename(&tmp, path).expect("move report into place");
}

fn with_suffix(path: &Path, suffix: &str) -> PathBuf {
    let mut s = path.as_os_str().to_owned();
    s.push(suffix);
    PathBuf::from(s)
}
