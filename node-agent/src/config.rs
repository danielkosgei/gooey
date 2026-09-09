//! Configuration from environment variables - no config file parser, to
//! keep this agent's own dependency footprint small (see docs/design.md
//! for the same reasoning applied to the HTTP client/server).

use std::path::PathBuf;
use std::time::Duration;

pub struct Config {
    /// This node's own id, as registered in the control-plane's node
    /// registry - used to derive this node's VM address range (see
    /// `network::tap_addresses`).
    pub node_id: String,
    pub firecracker_binary: String,
    pub runtime_dir: PathBuf,
    pub image_cache_dir: PathBuf,
    pub listen_addr: String,
    pub api_ready_timeout: Duration,
}

impl Config {
    pub fn from_env() -> Self {
        Config {
            node_id: env_or("NODE_AGENT_NODE_ID", "unconfigured-node"),
            firecracker_binary: env_or("NODE_AGENT_FIRECRACKER_BINARY", "firecracker"),
            runtime_dir: PathBuf::from(env_or("NODE_AGENT_RUNTIME_DIR", "/var/lib/gooey/run")),
            image_cache_dir: PathBuf::from(env_or(
                "NODE_AGENT_IMAGE_CACHE_DIR",
                "/var/lib/gooey/images",
            )),
            listen_addr: env_or("NODE_AGENT_LISTEN_ADDR", "127.0.0.1:7777"),
            api_ready_timeout: Duration::from_millis(
                env_or("NODE_AGENT_API_READY_TIMEOUT_MS", "2000")
                    .parse()
                    .unwrap_or(2000),
            ),
        }
    }
}

fn env_or(name: &str, default: &str) -> String {
    std::env::var(name).unwrap_or_else(|_| default.to_string())
}
