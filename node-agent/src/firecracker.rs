//! A thin client for Firecracker's API, spoken over the Unix domain
//! socket each Firecracker process exposes via `--api-sock`. Covers only
//! the endpoints needed to boot a VM: boot source, drives, machine
//! config, network interfaces, and the start action. See
//! <https://github.com/firecracker-microvm/firecracker/blob/main/src/firecracker/swagger/firecracker.yaml>
//! for the full API this is a subset of.

use crate::http;
use serde::Serialize;
use std::io;
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

#[derive(Debug)]
pub enum ClientError {
    Io(io::Error),
    Serialize(serde_json::Error),
    /// The socket never became connectable within the timeout - covers
    /// the startup race where Firecracker can die between "process
    /// launched" and "API socket ready" (see docs/design.md).
    SocketNeverReady,
    /// Firecracker accepted the connection but rejected the request.
    Rejected {
        status: u16,
        body: String,
    },
}

impl std::fmt::Display for ClientError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            ClientError::Io(e) => write!(f, "I/O error talking to firecracker: {e}"),
            ClientError::Serialize(e) => write!(f, "failed to serialize request body: {e}"),
            ClientError::SocketNeverReady => {
                write!(f, "firecracker's API socket never became ready")
            }
            ClientError::Rejected { status, body } => {
                write!(f, "firecracker rejected the request ({status}): {body}")
            }
        }
    }
}

impl From<io::Error> for ClientError {
    fn from(e: io::Error) -> Self {
        ClientError::Io(e)
    }
}

impl From<serde_json::Error> for ClientError {
    fn from(e: serde_json::Error) -> Self {
        ClientError::Serialize(e)
    }
}

pub struct Client {
    socket_path: PathBuf,
}

#[derive(Serialize)]
struct BootSource<'a> {
    kernel_image_path: &'a str,
    boot_args: &'a str,
}

#[derive(Serialize)]
struct Drive<'a> {
    drive_id: &'a str,
    path_on_host: &'a str,
    is_root_device: bool,
    is_read_only: bool,
}

#[derive(Serialize)]
struct MachineConfig {
    vcpu_count: u32,
    mem_size_mib: u32,
}

#[derive(Serialize)]
struct NetworkInterface<'a> {
    iface_id: &'a str,
    host_dev_name: &'a str,
}

#[derive(Serialize)]
struct InstanceAction<'a> {
    action_type: &'a str,
}

impl Client {
    pub fn new(socket_path: impl Into<PathBuf>) -> Self {
        Client {
            socket_path: socket_path.into(),
        }
    }

    /// Polls for the socket to become connectable, with backoff, instead
    /// of a fixed sleep - Firecracker can take a variable amount of time
    /// to bind it after the process starts, and the process itself can
    /// fail before ever doing so.
    pub fn wait_until_ready(&self, timeout: Duration) -> Result<(), ClientError> {
        let deadline = Instant::now() + timeout;
        let mut delay = Duration::from_millis(5);
        loop {
            if UnixStream::connect(&self.socket_path).is_ok() {
                return Ok(());
            }
            if Instant::now() >= deadline {
                return Err(ClientError::SocketNeverReady);
            }
            std::thread::sleep(delay);
            delay = (delay * 2).min(Duration::from_millis(200));
        }
    }

    pub fn set_boot_source(
        &self,
        kernel_image_path: &str,
        boot_args: &str,
    ) -> Result<(), ClientError> {
        self.put(
            "/boot-source",
            &BootSource {
                kernel_image_path,
                boot_args,
            },
        )
    }

    pub fn set_drive(
        &self,
        drive_id: &str,
        path_on_host: &str,
        is_root_device: bool,
        is_read_only: bool,
    ) -> Result<(), ClientError> {
        self.put(
            &format!("/drives/{drive_id}"),
            &Drive {
                drive_id,
                path_on_host,
                is_root_device,
                is_read_only,
            },
        )
    }

    pub fn set_machine_config(
        &self,
        vcpu_count: u32,
        mem_size_mib: u32,
    ) -> Result<(), ClientError> {
        self.put(
            "/machine-config",
            &MachineConfig {
                vcpu_count,
                mem_size_mib,
            },
        )
    }

    pub fn set_network_interface(
        &self,
        iface_id: &str,
        host_dev_name: &str,
    ) -> Result<(), ClientError> {
        self.put(
            &format!("/network-interfaces/{iface_id}"),
            &NetworkInterface {
                iface_id,
                host_dev_name,
            },
        )
    }

    /// `InstanceStart` - actually boots the VM once boot source, drives,
    /// machine config, and network interfaces are all configured.
    pub fn start_instance(&self) -> Result<(), ClientError> {
        self.put(
            "/actions",
            &InstanceAction {
                action_type: "InstanceStart",
            },
        )
    }

    fn put(&self, path: &str, body: &impl Serialize) -> Result<(), ClientError> {
        let body = serde_json::to_vec(body)?;
        let mut stream = UnixStream::connect(&self.socket_path)?;
        http::write_request(
            &mut stream,
            "PUT",
            path,
            "localhost",
            &[("Content-Type", "application/json")],
            &body,
        )?;
        let response = http::read_response(&mut stream)?;
        if response.is_success() {
            Ok(())
        } else {
            Err(ClientError::Rejected {
                status: response.status,
                body: String::from_utf8_lossy(&response.body).into_owned(),
            })
        }
    }
}

pub fn default_socket_path(runtime_dir: &Path, vm_id: &str) -> PathBuf {
    runtime_dir.join(format!("{vm_id}.sock"))
}

/// Where a VM's console output (Firecracker's own stdout/stderr, which
/// is where a `console=ttyS0` guest's serial output lands on the host -
/// see docs/design.md §1a) gets written.
pub fn default_console_log_path(runtime_dir: &Path, vm_id: &str) -> PathBuf {
    runtime_dir.join(format!("{vm_id}.console.log"))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Read;
    use std::os::unix::net::UnixListener;
    use std::thread;

    /// A minimal stand-in for Firecracker's API socket: accepts one
    /// connection, records the request, and replies with a canned
    /// response. Verifies the client's request-building and
    /// response-handling against a real Unix socket, without needing
    /// the actual `firecracker` binary (not installed in this
    /// environment - see docs/design.md).
    fn with_fake_firecracker<F>(
        respond_status: u16,
        respond_body: &'static [u8],
        test: F,
    ) -> http::Request
    where
        F: FnOnce(&Client) -> Result<(), ClientError>,
    {
        let dir = std::env::temp_dir().join(format!("fc-test-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let socket_path = dir.join(format!("{}.sock", rand_suffix()));
        let _ = std::fs::remove_file(&socket_path);

        let listener = UnixListener::bind(&socket_path).unwrap();
        let handle = thread::spawn(move || {
            let (mut conn, _) = listener.accept().unwrap();
            let request = http::read_request(&mut conn).unwrap();
            http::write_response(&mut conn, respond_status, respond_body).unwrap();
            request
        });

        let client = Client::new(&socket_path);
        let result = test(&client);
        let request = handle.join().unwrap();
        let _ = std::fs::remove_file(&socket_path);

        result.expect("client call should have succeeded against the fake server");
        request
    }

    fn rand_suffix() -> u64 {
        use std::time::{SystemTime, UNIX_EPOCH};
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos() as u64
    }

    #[test]
    fn set_boot_source_sends_the_expected_request() {
        let request = with_fake_firecracker(204, b"", |client| {
            client.set_boot_source("/images/vmlinux", "console=ttyS0 reboot=k panic=1")
        });

        assert_eq!(request.method, "PUT");
        assert_eq!(request.path, "/boot-source");
        let body: serde_json::Value = serde_json::from_slice(&request.body).unwrap();
        assert_eq!(body["kernel_image_path"], "/images/vmlinux");
        assert_eq!(body["boot_args"], "console=ttyS0 reboot=k panic=1");
    }

    #[test]
    fn set_drive_sends_the_expected_request() {
        let request = with_fake_firecracker(204, b"", |client| {
            client.set_drive("rootfs", "/images/rootfs.ext4", true, false)
        });

        assert_eq!(request.path, "/drives/rootfs");
        let body: serde_json::Value = serde_json::from_slice(&request.body).unwrap();
        assert_eq!(body["path_on_host"], "/images/rootfs.ext4");
        assert_eq!(body["is_root_device"], true);
        assert_eq!(body["is_read_only"], false);
    }

    #[test]
    fn set_machine_config_sends_the_expected_request() {
        let request = with_fake_firecracker(204, b"", |client| client.set_machine_config(2, 512));

        assert_eq!(request.path, "/machine-config");
        let body: serde_json::Value = serde_json::from_slice(&request.body).unwrap();
        assert_eq!(body["vcpu_count"], 2);
        assert_eq!(body["mem_size_mib"], 512);
    }

    #[test]
    fn set_network_interface_sends_the_expected_request() {
        let request = with_fake_firecracker(204, b"", |client| {
            client.set_network_interface("eth0", "tap0")
        });

        assert_eq!(request.path, "/network-interfaces/eth0");
        let body: serde_json::Value = serde_json::from_slice(&request.body).unwrap();
        assert_eq!(body["host_dev_name"], "tap0");
    }

    #[test]
    fn start_instance_sends_the_expected_request() {
        let request = with_fake_firecracker(204, b"", |client| client.start_instance());

        assert_eq!(request.path, "/actions");
        let body: serde_json::Value = serde_json::from_slice(&request.body).unwrap();
        assert_eq!(body["action_type"], "InstanceStart");
    }

    #[test]
    fn a_rejected_request_is_a_typed_error_not_a_panic() {
        let dir = std::env::temp_dir().join(format!("fc-test-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let socket_path = dir.join(format!("{}.sock", rand_suffix()));
        let _ = std::fs::remove_file(&socket_path);

        let listener = UnixListener::bind(&socket_path).unwrap();
        let handle = thread::spawn(move || {
            let (mut conn, _) = listener.accept().unwrap();
            let mut buf = [0u8; 4096];
            let _ = conn.read(&mut buf);
            http::write_response(&mut conn, 400, br#"{"fault_message":"nope"}"#).unwrap();
        });

        let client = Client::new(&socket_path);
        let result = client.set_machine_config(2, 512);
        handle.join().unwrap();
        let _ = std::fs::remove_file(&socket_path);

        match result {
            Err(ClientError::Rejected { status, body }) => {
                assert_eq!(status, 400);
                assert!(body.contains("nope"));
            }
            other => panic!("expected Rejected, got {other:?}"),
        }
    }

    #[test]
    fn wait_until_ready_times_out_on_a_socket_that_never_appears() {
        let client = Client::new("/nonexistent/path/does/not/exist.sock");
        let result = client.wait_until_ready(Duration::from_millis(50));
        assert!(matches!(result, Err(ClientError::SocketNeverReady)));
    }

    #[test]
    fn wait_until_ready_succeeds_once_the_socket_exists() {
        let dir = std::env::temp_dir().join(format!("fc-test-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let socket_path = dir.join(format!("{}.sock", rand_suffix()));
        let _ = std::fs::remove_file(&socket_path);

        let _listener = UnixListener::bind(&socket_path).unwrap();
        let client = Client::new(&socket_path);
        let result = client.wait_until_ready(Duration::from_secs(1));
        let _ = std::fs::remove_file(&socket_path);

        assert!(result.is_ok());
    }
}
