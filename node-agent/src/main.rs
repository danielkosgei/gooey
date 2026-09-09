//! Per-host agent for launching, stopping, and monitoring Firecracker
//! microVMs. See docs/design.md for the architecture, what was verified
//! and how, and what's explicitly deferred.

mod api;
mod config;
mod firecracker;
mod http;
mod image_cache;
mod network;
mod process;
mod vm_manager;

use config::Config;
use image_cache::ImageCache;
use std::net::TcpListener;
use std::sync::Arc;
use vm_manager::{FirecrackerLauncher, VmManager};

fn main() {
    let config = Config::from_env();

    if let Err(e) = std::fs::create_dir_all(&config.runtime_dir) {
        eprintln!(
            "node-agent: could not create runtime dir {}: {e}",
            config.runtime_dir.display()
        );
        std::process::exit(1);
    }

    let launcher = FirecrackerLauncher {
        firecracker_binary: config.firecracker_binary.clone(),
        runtime_dir: config.runtime_dir.clone(),
        image_cache: ImageCache::new(config.image_cache_dir.clone()),
        node_id: config.node_id.clone(),
        api_ready_timeout: config.api_ready_timeout,
    };

    let manager = Arc::new(VmManager::new(Arc::new(launcher)));

    let listener = match TcpListener::bind(&config.listen_addr) {
        Ok(listener) => listener,
        Err(e) => {
            eprintln!("node-agent: could not bind {}: {e}", config.listen_addr);
            std::process::exit(1);
        }
    };

    println!(
        "node-agent: listening on {} (node_id={})",
        config.listen_addr, config.node_id
    );

    if let Err(e) = api::serve(listener, manager) {
        eprintln!("node-agent: server error: {e}");
        std::process::exit(1);
    }
}
