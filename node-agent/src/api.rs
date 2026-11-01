//! The agent's own local HTTP API: `POST /vms` (start), `DELETE /vms/:id`
//! (stop), `GET /vms` / `GET /vms/:id` (status), `GET /healthz`.
//!
//! This is the interface a future caller - the control-plane scheduler,
//! or a human operator during development - drives the agent through.
//! Building *that* caller (the scheduler side) is explicitly out of
//! scope here: "Build deploy scheduler and placement engine" depends on
//! this task, not the other way round. See docs/design.md for why this
//! is HTTP rather than the agent joining distributed Erlang directly.

use crate::hotupgrade;
use crate::image_cache::{ImageCache, ImageKind};
use crate::http;
use crate::observe;
use crate::upgrade_sessions::Sessions;
use crate::vm_manager::{VmConfig, VmError, VmManager, VmStatus};
use serde::{Deserialize, Serialize};
use std::io;
use std::net::{TcpListener, TcpStream};
use std::sync::Arc;
use std::thread;
use std::time::Duration;

/// The guest agent's own fixed listen port - see
/// `control-plane/priv/guest_agent/gooey_upgrade_agent.erl`'s own
/// `?PORT`. Fixed, not configurable: every deployed release runs the
/// exact same guest agent, on the exact same port, inside its own
/// isolated VM - there's no multi-tenant port collision to avoid the
/// way there would be for a shared host process.
const GUEST_AGENT_PORT: u16 = 4499;

/// Per read from the guest, not per upgrade: it only has to outlast the
/// longest silent phase, the soak window (60s by default, configurable).
const HOT_UPGRADE_TIMEOUT: Duration = Duration::from_secs(600);

const STATUS_TIMEOUT: Duration = Duration::from_secs(5);

/// The guest observe agent's fixed port - `?DEFAULT_PORT` in
/// `control-plane/priv/guest_agent/gooey_observe_agent.erl`. Fixed for the
/// same reason as `GUEST_AGENT_PORT`.
const OBSERVE_AGENT_PORT: u16 = 4500;

/// A fresh sample scans every process on the node, which takes longer on a
/// busy one; the buffered read is quick. Both are bounded.
const OBSERVE_TIMEOUT: Duration = Duration::from_secs(10);

pub fn serve(
    listener: TcpListener,
    manager: Arc<VmManager>,
    image_cache: ImageCache,
) -> io::Result<()> {
    let sessions = Sessions::default();
    for stream in listener.incoming() {
        let stream = stream?;
        let manager = Arc::clone(&manager);
        let image_cache = image_cache.clone();
        let sessions = sessions.clone();
        thread::spawn(move || {
            if let Err(e) = handle_connection(stream, &manager, &image_cache, &sessions) {
                eprintln!("node-agent: error handling request: {e}");
            }
        });
    }
    Ok(())
}

fn handle_connection(
    mut stream: TcpStream,
    manager: &VmManager,
    image_cache: &ImageCache,
    sessions: &Sessions,
) -> io::Result<()> {
    let request = http::read_request(&mut stream)?;
    let (status, body) = route(&request, manager, image_cache, sessions);
    http::write_response(&mut stream, status, &body)
}

#[derive(Deserialize)]
struct StartVmRequest {
    vm_id: String,
    kernel_source: String,
    kernel_sha256: String,
    rootfs_source: String,
    rootfs_sha256: String,
    erts_source: String,
    erts_sha256: String,
    vcpu_count: u32,
    mem_size_mib: u32,
}

#[derive(Serialize, Deserialize)]
struct VmSummary {
    id: String,
    status: String,
}

#[derive(Serialize)]
struct ErrorBody {
    error: String,
}

#[derive(Deserialize)]
struct HotUpgradeApiRequest {
    release_name: String,
    current_vsn: String,
    new_vsn: String,
    package_source: String,
    package_sha256: String,
}

/// `status` is `"permanent"`, `"rolled_back"` (the health gate failed and
/// the previous release was restored) or `"failed"` - matching
/// `deploy/node_agent_client.gleam`'s own `decode_hot_upgrade_result`,
/// with `detail` the reason and `events` the guest agent's own phase-by-
/// phase log (pre-flight, suspend, install, health window, rollback ...;
/// empty when the failure happened before the guest was even reached).
/// A well-formed refusal (the guest agent said no, or
/// this agent couldn't even reach/fetch what it needed to try) is
/// still a `200` - the HTTP request itself succeeded; what failed is
/// the *upgrade*, exactly the same "well-formed body describes the
/// outcome" shape `VmSummary`'s own `Crashed(reason)` already uses.
#[derive(Deserialize)]
struct HotDowngradeApiRequest {
    release_name: String,
    current_vsn: String,
    target_vsn: String,
}

/// `GET /vms/:id/hot-upgrade`'s body: `HotUpgradeApiResponse` plus the
/// release the session is moving to.
#[derive(Serialize)]
struct HotUpgradeProgress {
    target_vsn: String,
    status: String,
    detail: String,
    events: Vec<String>,
}

#[derive(Serialize)]
struct ReleaseStatusResponse {
    current: String,
    permanent: String,
    busy: bool,
    last: String,
}

#[derive(Serialize)]
struct HotUpgradeApiResponse {
    status: String,
    detail: String,
    events: Vec<String>,
}

/// `POST /vms/:id/hot-upgrade`: fetches and verifies the package, then
/// relays it to the guest agent in the background (`upgrade_sessions`).
/// `202` with status `in_progress` once started; poll `GET` on the same
/// path for events and the outcome. `409` if one is already running.
fn hot_upgrade_vm(
    vm_id: &str,
    body: &[u8],
    manager: &VmManager,
    image_cache: &ImageCache,
    sessions: &Sessions,
) -> (u16, Vec<u8>) {
    let request: HotUpgradeApiRequest = match serde_json::from_slice(body) {
        Ok(r) => r,
        Err(e) => return error(400, &format!("invalid request body: {e}")),
    };

    let guest_ip = match manager.guest_ip(vm_id) {
        Some(ip) => ip,
        None => return error(404, "no such running VM"),
    };

    let package_path = match image_cache.ensure_cached(
        ImageKind::HotUpgradePackage,
        &request.package_source,
        &request.package_sha256,
    ) {
        Ok(path) => path,
        Err(e) => return finished("failed", format!("package fetch failed: {e}")),
    };
    let package = match std::fs::read(&package_path) {
        Ok(bytes) => bytes,
        Err(e) => return finished("failed", format!("could not read cached package: {e}")),
    };

    let target = request.new_vsn.clone();
    let started = sessions.start(vm_id, &target, move |on_event| {
        let upgrade_request = hotupgrade::UpgradeRequest {
            release_name: &request.release_name,
            current_vsn: &request.current_vsn,
            new_vsn: request.new_vsn.clone(),
            package: &package,
        };
        hotupgrade::send_upgrade(&guest_ip, GUEST_AGENT_PORT, &upgrade_request, HOT_UPGRADE_TIMEOUT, on_event)
    });
    started_or_busy(started)
}

/// `POST /vms/:id/hot-downgrade`: rolls a release that was already made
/// permanent back (see `hotupgrade::send_downgrade`) - same session and
/// polling as a hot upgrade.
fn hot_downgrade_vm(vm_id: &str, body: &[u8], manager: &VmManager, sessions: &Sessions) -> (u16, Vec<u8>) {
    let request: HotDowngradeApiRequest = match serde_json::from_slice(body) {
        Ok(r) => r,
        Err(e) => return error(400, &format!("invalid request body: {e}")),
    };
    let guest_ip = match manager.guest_ip(vm_id) {
        Some(ip) => ip,
        None => return error(404, "no such running VM"),
    };
    let target = request.target_vsn.clone();
    let started = sessions.start(vm_id, &target, move |on_event| {
        hotupgrade::send_downgrade(
            &guest_ip,
            GUEST_AGENT_PORT,
            &request.release_name,
            &request.current_vsn,
            &request.target_vsn,
            HOT_UPGRADE_TIMEOUT,
            on_event,
        )
    });
    started_or_busy(started)
}

fn started_or_busy(started: bool) -> (u16, Vec<u8>) {
    if started {
        json(
            202,
            &HotUpgradeApiResponse {
                status: "in_progress".to_string(),
                detail: String::new(),
                events: Vec::new(),
            },
        )
    } else {
        error(409, "a hot upgrade is already running for this VM")
    }
}

/// An attempt that ended before it was ever handed to the guest.
fn finished(status: &str, detail: String) -> (u16, Vec<u8>) {
    json(
        200,
        &HotUpgradeApiResponse {
            status: status.to_string(),
            detail,
            events: Vec::new(),
        },
    )
}

/// `GET /vms/:id/hot-upgrade`: the VM's latest upgrade or downgrade -
/// events so far, and its status (`in_progress`, `permanent`,
/// `rolled_back`, `failed`, or `lost` when the guest went away before a
/// final reply). `404` if this agent has none (e.g. it restarted since).
fn hot_upgrade_progress(vm_id: &str, sessions: &Sessions) -> (u16, Vec<u8>) {
    match sessions.get(vm_id) {
        Some(session) => json(
            200,
            &HotUpgradeProgress {
                target_vsn: session.target_vsn,
                status: session.status.name().to_string(),
                detail: session.status.detail(),
                events: session.events,
            },
        ),
        None => error(404, "no hot upgrade for this VM"),
    }
}

/// `GET /vms/:id/release-status`: the guest agent's own view - which
/// release is current and permanent, whether an upgrade is running, and
/// how the last one ended. `502` if the guest can't be reached.
fn release_status(vm_id: &str, manager: &VmManager) -> (u16, Vec<u8>) {
    let guest_ip = match manager.guest_ip(vm_id) {
        Some(ip) => ip,
        None => return error(404, "no such running VM"),
    };
    match hotupgrade::query_status(&guest_ip, GUEST_AGENT_PORT, STATUS_TIMEOUT) {
        Ok(status) => json(
            200,
            &ReleaseStatusResponse {
                current: status.current,
                permanent: status.permanent,
                busy: status.busy,
                last: status.last,
            },
        ),
        Err(e) => error(502, &e.to_string()),
    }
}

/// `GET /vms/:id/observe?since=<seq>&max=<n>&boot=<ms>`: runtime-health
/// snapshots from the guest's observe agent, newer than `since` (default 0:
/// all it has), at most `max` (default 5, at most `observe::MAX_BATCH`);
/// `boot` is the boot time the caller last saw, so a restarted node's
/// cursor is not trusted (see `observe::fetch`). The body
/// carries the guest's bookkeeping (`latest`, `oldest`, `dropped`,
/// `skipped`, `boot_ms`) so the reader can see gaps and restarts - see
/// `observe.rs`.
///
/// `GET /vms/:id/observe/sample` takes a fresh snapshot now instead.
///
/// `404` if there is no such running VM; `502` if its observe agent cannot
/// be reached (not running yet, or the VM booted before it existed).
fn observe_vm(
    vm_id: &str,
    query: Option<&str>,
    fresh: bool,
    manager: &VmManager,
) -> (u16, Vec<u8>) {
    let guest_ip = match manager.guest_ip(vm_id) {
        Some(ip) => ip,
        None => return error(404, "no such running VM"),
    };
    let since = match query_param(query, "since") {
        None => 0,
        Some(v) => match v.parse::<u64>() {
            Ok(n) => n,
            Err(_) => return error(400, "since must be a non-negative integer"),
        },
    };
    let max = match query_param(query, "max") {
        None => 5,
        Some(v) => match v.parse::<u32>() {
            Ok(n) if n >= 1 => n,
            _ => return error(400, "max must be a positive integer"),
        },
    };
    let boot = match query_param(query, "boot") {
        None => 0,
        Some(v) => match v.parse::<u64>() {
            Ok(n) => n,
            Err(_) => return error(400, "boot must be a non-negative integer"),
        },
    };
    let batch = if fresh {
        observe::sample_now(&guest_ip, OBSERVE_AGENT_PORT, OBSERVE_TIMEOUT)
    } else {
        observe::fetch(
            &guest_ip,
            OBSERVE_AGENT_PORT,
            since,
            max,
            boot,
            OBSERVE_TIMEOUT,
        )
    };
    match batch {
        Ok(batch) => json(
            200,
            &serde_json::json!({
                "vm_id": vm_id,
                "boot_ms": batch.boot_ms,
                "latest": batch.latest,
                "oldest": batch.oldest,
                "dropped": batch.dropped,
                "skipped": batch.skipped,
                "snapshots": batch.snapshots,
            }),
        ),
        Err(e) => error(502, &e.to_string()),
    }
}

fn query_param<'a>(query: Option<&'a str>, name: &str) -> Option<&'a str> {
    query?
        .split('&')
        .find_map(|kv| kv.strip_prefix(name)?.strip_prefix('='))
}

fn route(
    request: &http::Request,
    manager: &VmManager,
    image_cache: &ImageCache,
    sessions: &Sessions,
) -> (u16, Vec<u8>) {
    let (path, query) = split_query(&request.path);

    match (request.method.as_str(), path) {
        ("GET", "/healthz") => (200, br#"{"ok":true}"#.to_vec()),
        ("POST", p) if p.starts_with("/vms/") && p.ends_with("/hot-upgrade") => {
            let vm_id = &p["/vms/".len()..p.len() - "/hot-upgrade".len()];
            hot_upgrade_vm(vm_id, &request.body, manager, image_cache, sessions)
        }
        ("GET", p) if p.starts_with("/vms/") && p.ends_with("/hot-upgrade") => {
            hot_upgrade_progress(&p["/vms/".len()..p.len() - "/hot-upgrade".len()], sessions)
        }
        ("POST", p) if p.starts_with("/vms/") && p.ends_with("/hot-downgrade") => {
            let vm_id = &p["/vms/".len()..p.len() - "/hot-downgrade".len()];
            hot_downgrade_vm(vm_id, &request.body, manager, sessions)
        }
        ("GET", p) if p.starts_with("/vms/") && p.ends_with("/observe/sample") => {
            let vm_id = &p["/vms/".len()..p.len() - "/observe/sample".len()];
            observe_vm(vm_id, query, true, manager)
        }
        ("GET", p) if p.starts_with("/vms/") && p.ends_with("/observe") => {
            let vm_id = &p["/vms/".len()..p.len() - "/observe".len()];
            observe_vm(vm_id, query, false, manager)
        }
        ("GET", p) if p.starts_with("/vms/") && p.ends_with("/release-status") => {
            release_status(&p["/vms/".len()..p.len() - "/release-status".len()], manager)
        }
        ("GET", "/vms") => {
            let vms: Vec<VmSummary> = manager
                .list()
                .into_iter()
                .map(|(id, status)| VmSummary {
                    id,
                    status: status_str(&status),
                })
                .collect();
            json(200, &vms)
        }
        ("POST", "/vms") => start_vm(&request.body, manager),
        ("GET", p) if p.starts_with("/vms/") => match manager.status(&p["/vms/".len()..]) {
            Some(status) => json(
                200,
                &VmSummary {
                    id: p["/vms/".len()..].to_string(),
                    status: status_str(&status),
                },
            ),
            None => error(404, "no such VM"),
        },
        ("DELETE", p) if p.starts_with("/vms/") => {
            let vm_id = &p["/vms/".len()..];
            let force = query.map(|q| q.contains("force=true")).unwrap_or(false);
            match manager.stop_vm(vm_id, force) {
                Ok(()) => (204, Vec::new()),
                Err(VmError::NotFound(_)) => error(404, "no such VM"),
                Err(e) => error(500, &e.to_string()),
            }
        }
        _ => error(404, "not found"),
    }
}

fn start_vm(body: &[u8], manager: &VmManager) -> (u16, Vec<u8>) {
    let request: StartVmRequest = match serde_json::from_slice(body) {
        Ok(r) => r,
        Err(e) => return error(400, &format!("invalid request body: {e}")),
    };

    let config = VmConfig {
        vm_id: request.vm_id.clone(),
        kernel_source: request.kernel_source,
        kernel_sha256: request.kernel_sha256,
        rootfs_source: request.rootfs_source,
        rootfs_sha256: request.rootfs_sha256,
        erts_source: request.erts_source,
        erts_sha256: request.erts_sha256,
        vcpu_count: request.vcpu_count,
        mem_size_mib: request.mem_size_mib,
    };

    match manager.start_vm(config) {
        Ok(()) => json(
            201,
            &VmSummary {
                id: request.vm_id,
                status: status_str(&VmStatus::Running),
            },
        ),
        Err(VmError::AlreadyExists(_)) => error(409, "a VM with this id is still starting, running or stopping"),
        Err(e) => error(500, &e.to_string()),
    }
}

fn status_str(status: &VmStatus) -> String {
    match status {
        VmStatus::Starting => "starting".to_string(),
        VmStatus::Running => "running".to_string(),
        VmStatus::Stopping => "stopping".to_string(),
        VmStatus::Stopped => "stopped".to_string(),
        VmStatus::Crashed(reason) => format!("crashed: {reason}"),
    }
}

fn json(status: u16, body: &impl Serialize) -> (u16, Vec<u8>) {
    (status, serde_json::to_vec(body).unwrap_or_default())
}

fn error(status: u16, message: &str) -> (u16, Vec<u8>) {
    json(
        status,
        &ErrorBody {
            error: message.to_string(),
        },
    )
}

/// Splits `"/vms/abc?force=true"` into `("/vms/abc", Some("force=true"))`.
fn split_query(path: &str) -> (&str, Option<&str>) {
    match path.split_once('?') {
        Some((path, query)) => (path, Some(query)),
        None => (path, None),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::vm_manager::test_support::FakeLauncher;
    use std::io::{Read, Write};
    use std::net::TcpStream;

    fn start_test_server() -> (std::net::SocketAddr, Arc<VmManager>) {
        let manager = Arc::new(VmManager::new(Arc::new(FakeLauncher::default())));
        start_test_server_with_manager(manager)
    }

    fn start_test_server_with_manager(
        manager: Arc<VmManager>,
    ) -> (std::net::SocketAddr, Arc<VmManager>) {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let manager_for_server = Arc::clone(&manager);
        let image_cache = ImageCache::new(test_cache_dir());
        thread::spawn(move || {
            serve(listener, manager_for_server, image_cache).unwrap();
        });
        (addr, manager)
    }

    fn test_cache_dir() -> std::path::PathBuf {
        std::env::temp_dir().join(format!(
            "node-agent-api-test-cache-{}-{}",
            std::process::id(),
            rand_suffix()
        ))
    }

    fn config(vm_id: &str) -> VmConfig {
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

    fn rand_suffix() -> u64 {
        use std::time::{SystemTime, UNIX_EPOCH};
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos() as u64
    }

    fn request(
        addr: std::net::SocketAddr,
        method: &str,
        path: &str,
        body: &[u8],
    ) -> http::Response {
        let mut stream = TcpStream::connect(addr).unwrap();
        http::write_request(&mut stream, method, path, "localhost", &[], body).unwrap();
        stream.flush().unwrap();
        http::read_response(&mut stream).unwrap()
    }

    #[test]
    fn healthz_reports_ok() {
        let (addr, _manager) = start_test_server();
        let response = request(addr, "GET", "/healthz", b"");
        assert_eq!(response.status, 200);
    }

    #[test]
    fn full_lifecycle_over_http() {
        let (addr, _manager) = start_test_server();

        let start_body = br#"{
            "vm_id": "vm-http-1",
            "kernel_source": "file:///dev/null",
            "kernel_sha256": "x",
            "rootfs_source": "file:///dev/null",
            "rootfs_sha256": "x",
            "erts_source": "file:///dev/null",
            "erts_sha256": "x",
            "vcpu_count": 1,
            "mem_size_mib": 128
        }"#;
        let started = request(addr, "POST", "/vms", start_body);
        assert_eq!(started.status, 201);

        let listed = request(addr, "GET", "/vms", b"");
        assert_eq!(listed.status, 200);
        let vms: Vec<VmSummary> = serde_json::from_slice(&listed.body).unwrap();
        assert!(
            vms.iter()
                .any(|v| v.id == "vm-http-1" && v.status == "running")
        );

        let single = request(addr, "GET", "/vms/vm-http-1", b"");
        assert_eq!(single.status, 200);

        let stopped = request(addr, "DELETE", "/vms/vm-http-1", b"");
        assert_eq!(stopped.status, 204);
    }

    #[test]
    fn starting_a_duplicate_vm_id_is_a_conflict() {
        let (addr, _manager) = start_test_server();
        let body = br#"{
            "vm_id": "vm-http-2",
            "kernel_source": "file:///dev/null",
            "kernel_sha256": "x",
            "rootfs_source": "file:///dev/null",
            "rootfs_sha256": "x",
            "erts_source": "file:///dev/null",
            "erts_sha256": "x",
            "vcpu_count": 1,
            "mem_size_mib": 128
        }"#;
        assert_eq!(request(addr, "POST", "/vms", body).status, 201);
        assert_eq!(request(addr, "POST", "/vms", body).status, 409);
    }

    #[test]
    fn status_of_an_unknown_vm_is_404() {
        let (addr, _manager) = start_test_server();
        let response = request(addr, "GET", "/vms/does-not-exist", b"");
        assert_eq!(response.status, 404);
    }

    #[test]
    fn stopping_an_unknown_vm_is_404() {
        let (addr, _manager) = start_test_server();
        let response = request(addr, "DELETE", "/vms/does-not-exist", b"");
        assert_eq!(response.status, 404);
    }

    #[test]
    fn an_unroutable_path_is_404() {
        let (addr, _manager) = start_test_server();
        let response = request(addr, "GET", "/nonsense", b"");
        assert_eq!(response.status, 404);
    }

    #[test]
    fn a_malformed_start_request_is_400() {
        let (addr, _manager) = start_test_server();
        let response = request(addr, "POST", "/vms", b"not json");
        assert_eq!(response.status, 400);
    }

    #[test]
    fn hot_upgrade_of_an_unknown_vm_is_404() {
        let (addr, _manager) = start_test_server();
        let body = br#"{"release_name":"a","current_vsn":"1","new_vsn":"2","package_source":"file:///dev/null","package_sha256":"x"}"#;
        let response = request(addr, "POST", "/vms/does-not-exist/hot-upgrade", body);
        assert_eq!(response.status, 404);
    }

    /// Reads what a client sent until a quiet gap, not "until a short
    /// read" - the client's header and package bytes can arrive as two
    /// separate TCP reads even on loopback (see hotupgrade.rs's own
    /// `read_until_quiet` for the same fix on that side).
    fn read_request_bytes(conn: &mut TcpStream) -> Vec<u8> {
        conn.set_read_timeout(Some(std::time::Duration::from_millis(300)))
            .unwrap();
        let mut buf = [0u8; 4096];
        let mut received = Vec::new();
        loop {
            match conn.read(&mut buf) {
                Ok(0) => break,
                Ok(n) => received.extend_from_slice(&buf[..n]),
                Err(e)
                    if e.kind() == std::io::ErrorKind::WouldBlock
                        || e.kind() == std::io::ErrorKind::TimedOut =>
                {
                    if !received.is_empty() {
                        break;
                    }
                }
                Err(_) => break,
            }
        }
        received
    }

    /// Polls `GET /vms/:id/hot-upgrade` until the session has an outcome.
    fn poll_until_done(addr: std::net::SocketAddr, vm_id: &str) -> serde_json::Value {
        for _ in 0..200 {
            let response = request(addr, "GET", &format!("/vms/{vm_id}/hot-upgrade"), b"");
            assert_eq!(response.status, 200);
            let body: serde_json::Value = serde_json::from_slice(&response.body).unwrap();
            if body["status"] != "in_progress" {
                return body;
            }
            thread::sleep(std::time::Duration::from_millis(20));
        }
        panic!("hot upgrade never finished");
    }

    /// The whole relay surface against one fake guest agent, standing in
    /// on the guest agent's own fixed port (`GUEST_AGENT_PORT`) - one test,
    /// so nothing else in the crate binds that port concurrently. The
    /// guest answers, in order: the upgrade, a STATUS, and a downgrade.
    #[test]
    fn hot_upgrade_status_and_downgrade_are_relayed_to_the_guest_agent() {
        let guest_listener = TcpListener::bind(("127.0.0.1", GUEST_AGENT_PORT)).unwrap();
        let guest = thread::spawn(move || {
            let replies: [&[u8]; 3] = [
                b"EVENT installed ms=6\nEVENT soaking window_ms=100\nOK 1.0.1\n",
                b"STATUS current=1.0.1 permanent=1.0.1 busy=false last=1.0.1:permanent\n",
                b"EVENT downgrade_started from=1.0.1 to=1.0.0\nOK 1.0.0\n",
            ];
            let mut received = Vec::new();
            for reply in replies {
                let (mut conn, _) = guest_listener.accept().unwrap();
                received.push(read_request_bytes(&mut conn));
                conn.write_all(reply).unwrap();
            }
            received
        });

        let launcher = FakeLauncher {
            binary: "sleep".to_string(),
            args: vec!["30".to_string()],
            guest_ip: Some("127.0.0.1".to_string()),
        };
        let manager = Arc::new(VmManager::new(Arc::new(launcher)));
        manager.start_vm(config("vm-hotupgrade-1")).unwrap();
        let (addr, _manager) = start_test_server_with_manager(manager);

        // Nothing started yet.
        assert_eq!(request(addr, "GET", "/vms/vm-hotupgrade-1/hot-upgrade", b"").status, 404);

        // The package source is a real `file://` path - `ImageCache`
        // fetches and verifies it exactly like a boot-time image, the
        // same real code path production traffic goes through.
        let package_bytes = b"fake-hot-upgrade-package-bytes";
        let package_path = test_cache_dir();
        std::fs::create_dir_all(package_path.parent().unwrap()).unwrap();
        std::fs::write(&package_path, package_bytes).unwrap();
        let sha256 = {
            use sha2::{Digest, Sha256};
            let mut hasher = Sha256::new();
            hasher.update(package_bytes);
            hasher
                .finalize()
                .iter()
                .fold(String::new(), |mut acc, b| {
                    acc.push_str(&format!("{b:02x}"));
                    acc
                })
        };

        let body = format!(
            r#"{{"release_name":"myapp","current_vsn":"1.0.0","new_vsn":"1.0.1","package_source":"file://{}","package_sha256":"{}"}}"#,
            package_path.display(),
            sha256
        );
        let response = request(addr, "POST", "/vms/vm-hotupgrade-1/hot-upgrade", body.as_bytes());
        assert_eq!(response.status, 202);
        let started: serde_json::Value = serde_json::from_slice(&response.body).unwrap();
        assert_eq!(started["status"], "in_progress");

        let done = poll_until_done(addr, "vm-hotupgrade-1");
        assert_eq!(done["status"], "permanent");
        assert_eq!(done["target_vsn"], "1.0.1");
        assert_eq!(done["events"][0], "installed ms=6");
        assert_eq!(done["events"][1], "soaking window_ms=100");

        let status = request(addr, "GET", "/vms/vm-hotupgrade-1/release-status", b"");
        assert_eq!(status.status, 200);
        let status: serde_json::Value = serde_json::from_slice(&status.body).unwrap();
        assert_eq!(status["permanent"], "1.0.1");
        assert_eq!(status["busy"], false);
        assert_eq!(status["last"], "1.0.1:permanent");

        let downgrade = request(
            addr,
            "POST",
            "/vms/vm-hotupgrade-1/hot-downgrade",
            br#"{"release_name":"myapp","current_vsn":"1.0.1","target_vsn":"1.0.0"}"#,
        );
        assert_eq!(downgrade.status, 202);
        let done = poll_until_done(addr, "vm-hotupgrade-1");
        assert_eq!(done["status"], "permanent");
        assert_eq!(done["events"][0], "downgrade_started from=1.0.1 to=1.0.0");

        let received = guest.join().unwrap();
        let upgrade_sent = String::from_utf8_lossy(&received[0]);
        assert!(upgrade_sent.starts_with(&format!(
            "HOTUPGRADE myapp 1.0.0 1.0.1 {}\n",
            package_bytes.len()
        )));
        assert!(upgrade_sent.ends_with("fake-hot-upgrade-package-bytes"));
        assert_eq!(received[1], b"STATUS\n");
        assert_eq!(received[2], b"DOWNGRADE myapp 1.0.1 1.0.0\n");
    }

    /// `GET /vms/:id/observe` relays to the guest's observe agent on its
    /// fixed port (`OBSERVE_AGENT_PORT`) - one test, so nothing else in
    /// the crate binds that port concurrently.
    #[test]
    fn observe_snapshots_are_relayed_from_the_guest_agent() {
        let launcher = FakeLauncher {
            binary: "sleep".to_string(),
            args: vec!["30".to_string()],
            guest_ip: Some("127.0.0.1".to_string()),
        };
        let manager = Arc::new(VmManager::new(Arc::new(launcher)));
        manager.start_vm(config("vm-observe-1")).unwrap();
        let (addr, _manager) = start_test_server_with_manager(manager);

        // No such VM; a malformed cursor; a guest with nothing listening.
        assert_eq!(request(addr, "GET", "/vms/nope/observe", b"").status, 404);
        assert_eq!(
            request(addr, "GET", "/vms/vm-observe-1/observe?since=banana", b"").status,
            400
        );
        assert_eq!(
            request(addr, "GET", "/vms/vm-observe-1/observe?max=0", b"").status,
            400
        );
        let absent = request(addr, "GET", "/vms/vm-observe-1/observe", b"");
        assert_eq!(absent.status, 502);

        let guest_listener = TcpListener::bind(("127.0.0.1", OBSERVE_AGENT_PORT)).unwrap();
        let guest = thread::spawn(move || {
            let replies: [&[u8]; 2] = [
                b"OK count=2 latest=9 oldest=4 boot=1700000000000 dropped=3 skipped=1\n\
                  {\"seq\":8,\"process_count\":41}\n{\"seq\":9,\"process_count\":42}\n",
                b"OK count=1 latest=10 oldest=5 boot=1700000000000 dropped=3 skipped=1\n\
                  {\"seq\":10,\"process_count\":43}\n",
            ];
            let mut received = Vec::new();
            for reply in replies {
                let (mut conn, _) = guest_listener.accept().unwrap();
                received.push(read_request_bytes(&mut conn));
                conn.write_all(reply).unwrap();
            }
            received
        });

        let response = request(
            addr,
            "GET",
            "/vms/vm-observe-1/observe?since=7&max=2&boot=1700000000000",
            b"",
        );
        assert_eq!(response.status, 200);
        let body: serde_json::Value = serde_json::from_slice(&response.body).unwrap();
        assert_eq!(body["vm_id"], "vm-observe-1");
        assert_eq!(body["latest"], 9);
        assert_eq!(body["oldest"], 4);
        assert_eq!(body["dropped"], 3);
        assert_eq!(body["skipped"], 1);
        assert_eq!(body["boot_ms"], 1_700_000_000_000u64);
        assert_eq!(body["snapshots"].as_array().unwrap().len(), 2);
        assert_eq!(body["snapshots"][1]["process_count"], 42);

        let fresh = request(addr, "GET", "/vms/vm-observe-1/observe/sample", b"");
        assert_eq!(fresh.status, 200);
        let body: serde_json::Value = serde_json::from_slice(&fresh.body).unwrap();
        assert_eq!(body["snapshots"][0]["seq"], 10);

        let received = guest.join().unwrap();
        assert_eq!(received[0], b"SNAPSHOTS 7 2 1700000000000\n");
        assert_eq!(received[1], b"SAMPLE\n");
    }
}
