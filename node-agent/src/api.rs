//! The agent's own local HTTP API: `POST /vms` (start), `DELETE /vms/:id`
//! (stop), `GET /vms` / `GET /vms/:id` (status), `GET /healthz`.
//!
//! This is the interface a future caller - the control-plane scheduler,
//! or a human operator during development - drives the agent through.
//! Building *that* caller (the scheduler side) is explicitly out of
//! scope here: "Build deploy scheduler and placement engine" depends on
//! this task, not the other way round. See docs/design.md for why this
//! is HTTP rather than the agent joining distributed Erlang directly.

use crate::http;
use crate::vm_manager::{VmConfig, VmError, VmManager, VmStatus};
use serde::{Deserialize, Serialize};
use std::io;
use std::net::{TcpListener, TcpStream};
use std::sync::Arc;
use std::thread;

pub fn serve(listener: TcpListener, manager: Arc<VmManager>) -> io::Result<()> {
    for stream in listener.incoming() {
        let stream = stream?;
        let manager = Arc::clone(&manager);
        thread::spawn(move || {
            if let Err(e) = handle_connection(stream, &manager) {
                eprintln!("node-agent: error handling request: {e}");
            }
        });
    }
    Ok(())
}

fn handle_connection(mut stream: TcpStream, manager: &VmManager) -> io::Result<()> {
    let request = http::read_request(&mut stream)?;
    let (status, body) = route(&request, manager);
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

fn route(request: &http::Request, manager: &VmManager) -> (u16, Vec<u8>) {
    let (path, query) = split_query(&request.path);

    match (request.method.as_str(), path) {
        ("GET", "/healthz") => (200, br#"{"ok":true}"#.to_vec()),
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
        Err(VmError::AlreadyExists(_)) => error(409, "a VM with this id is already registered"),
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
    use std::io::Write;
    use std::net::TcpStream;

    fn start_test_server() -> (std::net::SocketAddr, Arc<VmManager>) {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let manager = Arc::new(VmManager::new(Arc::new(FakeLauncher::default())));
        let manager_for_server = Arc::clone(&manager);
        thread::spawn(move || {
            serve(listener, manager_for_server).unwrap();
        });
        (addr, manager)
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
}
