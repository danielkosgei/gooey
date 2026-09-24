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

const HOT_UPGRADE_TIMEOUT: Duration = Duration::from_secs(120);

pub fn serve(
    listener: TcpListener,
    manager: Arc<VmManager>,
    image_cache: ImageCache,
) -> io::Result<()> {
    for stream in listener.incoming() {
        let stream = stream?;
        let manager = Arc::clone(&manager);
        let image_cache = image_cache.clone();
        thread::spawn(move || {
            if let Err(e) = handle_connection(stream, &manager, &image_cache) {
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
) -> io::Result<()> {
    let request = http::read_request(&mut stream)?;
    let (status, body) = route(&request, manager, image_cache);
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
#[derive(Serialize)]
struct HotUpgradeApiResponse {
    status: String,
    detail: String,
    events: Vec<String>,
}

fn hot_upgrade_vm(
    vm_id: &str,
    body: &[u8],
    manager: &VmManager,
    image_cache: &ImageCache,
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
        Err(e) => {
            return json(
                200,
                &HotUpgradeApiResponse {
                    status: "failed".to_string(),
                    detail: format!("package fetch failed: {e}"),
                    events: Vec::new(),
                },
            );
        }
    };
    let package = match std::fs::read(&package_path) {
        Ok(bytes) => bytes,
        Err(e) => {
            return json(
                200,
                &HotUpgradeApiResponse {
                    status: "failed".to_string(),
                    detail: format!("could not read cached package: {e}"),
                    events: Vec::new(),
                },
            );
        }
    };

    let upgrade_request = hotupgrade::UpgradeRequest {
        release_name: &request.release_name,
        current_vsn: &request.current_vsn,
        new_vsn: request.new_vsn,
        package: &package,
    };

    match hotupgrade::send_upgrade(&guest_ip, GUEST_AGENT_PORT, &upgrade_request, HOT_UPGRADE_TIMEOUT) {
        Ok(report) => {
            let (status, detail) = match report.outcome {
                hotupgrade::Outcome::Permanent => ("permanent", String::new()),
                hotupgrade::Outcome::RolledBack(reasons) => ("rolled_back", reasons),
                hotupgrade::Outcome::Failed(reason) => ("failed", reason),
            };
            json(
                200,
                &HotUpgradeApiResponse {
                    status: status.to_string(),
                    detail,
                    events: report.events,
                },
            )
        }
        Err(e) => json(
            200,
            &HotUpgradeApiResponse {
                status: "failed".to_string(),
                detail: e.to_string(),
                events: Vec::new(),
            },
        ),
    }
}

fn route(request: &http::Request, manager: &VmManager, image_cache: &ImageCache) -> (u16, Vec<u8>) {
    let (path, query) = split_query(&request.path);

    match (request.method.as_str(), path) {
        ("GET", "/healthz") => (200, br#"{"ok":true}"#.to_vec()),
        ("POST", p) if p.starts_with("/vms/") && p.ends_with("/hot-upgrade") => {
            let vm_id = &p["/vms/".len()..p.len() - "/hot-upgrade".len()];
            hot_upgrade_vm(vm_id, &request.body, manager, image_cache)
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

    #[test]
    fn hot_upgrade_relays_the_package_and_reports_the_guest_agents_own_reply() {
        // A real (fake) guest agent, standing in on the guest agent's
        // own fixed port - see this module's own `GUEST_AGENT_PORT`.
        // Only this one test in the whole crate binds it, so no
        // cross-test port collision under `cargo test`'s default
        // parallelism.
        let guest_listener = TcpListener::bind(("127.0.0.1", GUEST_AGENT_PORT)).unwrap();
        let guest = thread::spawn(move || {
            let (mut conn, _) = guest_listener.accept().unwrap();
            // Reads until a quiet gap, not "until a short read" - the
            // client's header and package bytes can arrive as two
            // separate TCP reads even on loopback, which made a
            // short-read-means-done heuristic here genuinely flaky
            // (found for real, not hypothetical - see hotupgrade.rs's
            // own `read_until_quiet` for the same fix on that side).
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
            conn.write_all(b"EVENT installed ms=6\nOK 1.0.1\n").unwrap();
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
        assert_eq!(response.status, 200);
        let response_json: serde_json::Value = serde_json::from_slice(&response.body).unwrap();
        assert_eq!(response_json["status"], "permanent");
        assert_eq!(response_json["events"][0], "installed ms=6");

        let received = guest.join().unwrap();
        let received_str = String::from_utf8_lossy(&received);
        assert!(received_str.starts_with(&format!(
            "HOTUPGRADE myapp 1.0.0 1.0.1 {}\n",
            package_bytes.len()
        )));
        assert!(received_str.ends_with("fake-hot-upgrade-package-bytes"));
    }
}
