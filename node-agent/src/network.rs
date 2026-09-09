//! Per-VM tap device creation/teardown and addressing.
//!
//! Addressing scheme (see docs/design.md for the full writeup and the
//! known gap it leaves): each node owns `172.16.<node_slot>.0/24` for
//! its VMs, `node_slot` a deterministic hash of the node's own id -
//! deliberately a separate range from the WireGuard host-overlay
//! addresses (`10.100.0.0/16`, see control-plane/docs/wireguard-mesh.md),
//! not a subdivision of it: that /16 only has two free octets, not
//! enough to encode region, node, *and* per-VM addressing at once.
//! Within a node's /24, each VM gets a point-to-point /30 (host side +
//! guest side), selected by a hash of the VM's own id - up to 64 VMs per
//! node. Both hashes are pure functions of an id, not tracked allocation
//! state, matching the same philosophy as the WireGuard overlay-IP
//! assignment.
//!
//! **Known gap, not solved here**: for a VM to be reachable *from
//! another node*, that node's WireGuard peer entry for this node needs
//! `AllowedIPs` to include this node's whole `/24` VM range, not just
//! its single host overlay IP. `wireguard/reconcile.sh` doesn't do that
//! yet - it would need to compute this same `node_slot` for every peer,
//! which needs either a shared implementation or a registry column.
//! Left as a concrete, specific follow-up.

use std::fmt;
use std::io;
use std::process::Command;

#[derive(Debug)]
pub enum NetworkError {
    Io(io::Error),
    CommandFailed { command: String, stderr: String },
}

impl fmt::Display for NetworkError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            NetworkError::Io(e) => write!(f, "I/O error: {e}"),
            NetworkError::CommandFailed { command, stderr } => {
                write!(f, "`{command}` failed: {}", stderr.trim())
            }
        }
    }
}

impl From<io::Error> for NetworkError {
    fn from(e: io::Error) -> Self {
        NetworkError::Io(e)
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TapAddresses {
    /// This node's side of the point-to-point link, as a /30 CIDR - what
    /// gets assigned to the host-side tap device.
    pub host_cidr: String,
    /// The address the guest (inside the microVM) should configure on
    /// its side - passed through as a boot arg/config, not assigned by
    /// this agent (the agent doesn't reach inside the guest).
    pub guest_ip: String,
}

/// Deterministic addressing for one VM's tap device - a pure function of
/// (node_id, vm_id), not tracked allocation state (see the module doc
/// comment).
pub fn tap_addresses(node_id: &str, vm_id: &str) -> TapAddresses {
    let node_slot = 1 + slot_from_id(node_id, 254); // 1..=255
    let vm_slot = slot_from_id(vm_id, 63); // 0..=63 -> up to 64 VMs/node
    let base = vm_slot as u32 * 4;

    TapAddresses {
        host_cidr: format!("172.16.{node_slot}.{}/30", base + 1),
        guest_ip: format!("172.16.{node_slot}.{}", base + 2),
    }
}

fn slot_from_id(id: &str, max: u8) -> u8 {
    let sum: u32 = id.bytes().map(u32::from).sum();
    (sum % (max as u32 + 1)) as u8
}

/// Creates a tap device, brings it up, and assigns it `host_cidr`. Not
/// atomic across the three `ip` calls - if this fails partway through,
/// call `delete_tap` to clean up rather than retrying `create_tap`
/// directly (it doesn't check for a partially-created device).
pub fn create_tap(name: &str, host_cidr: &str) -> Result<(), NetworkError> {
    run("ip", &["tuntap", "add", "dev", name, "mode", "tap"])?;
    run("ip", &["link", "set", name, "up"])?;
    run("ip", &["address", "add", host_cidr, "dev", name])?;
    Ok(())
}

/// Idempotent: a tap device that doesn't exist (already cleaned up, or
/// never fully created) isn't an error - this is also what a startup
/// reconciliation sweep for orphaned state (see docs/design.md) should
/// call for anything it doesn't recognize.
pub fn delete_tap(name: &str) -> Result<(), NetworkError> {
    if !exists(name)? {
        return Ok(());
    }
    // Best-effort: a device already down shouldn't block deletion.
    let _ = run("ip", &["link", "set", name, "down"]);
    run("ip", &["tuntap", "del", "dev", name, "mode", "tap"])
}

fn exists(name: &str) -> Result<bool, NetworkError> {
    let output = Command::new("ip").args(["link", "show", name]).output()?;
    Ok(output.status.success())
}

fn run(cmd: &str, args: &[&str]) -> Result<(), NetworkError> {
    let output = Command::new(cmd).args(args).output()?;
    if output.status.success() {
        Ok(())
    } else {
        Err(NetworkError::CommandFailed {
            command: format!("{cmd} {}", args.join(" ")),
            stderr: String::from_utf8_lossy(&output.stderr).into_owned(),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tap_addresses_are_deterministic() {
        let a = tap_addresses("node-1", "vm-1");
        let b = tap_addresses("node-1", "vm-1");
        assert_eq!(a, b);
    }

    #[test]
    fn different_vms_on_the_same_node_get_different_addresses() {
        let a = tap_addresses("node-1", "vm-1");
        let b = tap_addresses("node-1", "vm-2");
        assert_ne!(a.host_cidr, b.host_cidr);
    }

    #[test]
    fn different_nodes_get_different_ranges() {
        let a = tap_addresses("node-1", "vm-1");
        let b = tap_addresses("node-2", "vm-1");
        assert_ne!(a.host_cidr, b.host_cidr);
    }

    #[test]
    fn host_and_guest_are_adjacent_addresses_in_a_slash_30() {
        let addrs = tap_addresses("node-1", "vm-1");
        let (host_ip, prefix) = addrs.host_cidr.split_once('/').unwrap();
        assert_eq!(prefix, "30");

        let host_last_octet: u32 = host_ip.rsplit('.').next().unwrap().parse().unwrap();
        let guest_last_octet: u32 = addrs.guest_ip.rsplit('.').next().unwrap().parse().unwrap();
        assert_eq!(guest_last_octet, host_last_octet + 1);
    }

    #[test]
    fn delete_tap_on_a_nonexistent_device_is_not_an_error() {
        let result = delete_tap("gooey-definitely-does-not-exist-tap0");
        assert!(result.is_ok());
    }
}
