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
use std::mem;
use std::net::Ipv4Addr;
use std::os::unix::io::RawFd;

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

// Talks to the kernel directly via ioctl rather than shelling out to
// `ip`, deliberately - see docs/design.md for the full story, but in
// short: file-capability-based unprivileged operation (setcap
// cap_net_admin+ep on this binary, no root) is the intended deployment
// model, and this exact iproute2 build was found (via strace, on real
// hardware) to unconditionally capset() away its OWN inherited
// CAP_NET_ADMIN at startup before ever reaching the ioctl it needs -
// that's a property of `ip`'s own process, invisible to and
// unrecoverable by whatever invoked it. Doing the ioctls ourselves,
// in-process, means the capability this binary was granted at exec
// time is the one actually used.

const IFF_TAP: libc::c_short = 0x0002;
const IFF_NO_PI: libc::c_short = 0x1000;
const IFF_UP: libc::c_short = 0x1;
const IFF_RUNNING: libc::c_short = 0x40;

// Not exposed by the `libc` crate - these are Linux TUN/TAP driver
// specifics from <linux/if_tun.h>, not general POSIX. Values are the
// kernel's stable ABI encoding of `_IOW('T', 202, int)` and
// `_IOW('T', 203, int)` respectively (unchanged since the driver's
// introduction), reproduced here rather than adding a dependency for
// two constants.
const TUNSETIFF: libc::c_ulong = 0x400454ca;
const TUNSETPERSIST: libc::c_ulong = 0x400454cb;

#[repr(C)]
union IfrIfru {
    flags: libc::c_short,
    addr_in: libc::sockaddr_in,
}

#[repr(C)]
struct Ifreq {
    name: [libc::c_char; libc::IFNAMSIZ],
    ifru: IfrIfru,
}

impl Ifreq {
    fn with_name(name: &str) -> Result<Self, NetworkError> {
        if name.len() >= libc::IFNAMSIZ {
            return Err(NetworkError::Io(io::Error::new(
                io::ErrorKind::InvalidInput,
                format!("interface name '{name}' is too long"),
            )));
        }
        let mut ifr: Ifreq = unsafe { mem::zeroed() };
        for (dst, src) in ifr.name.iter_mut().zip(name.bytes()) {
            *dst = src as libc::c_char;
        }
        Ok(ifr)
    }
}

fn ioctl_named(
    fd: RawFd,
    request: libc::c_ulong,
    ifr: &mut Ifreq,
    action: &'static str,
) -> Result<(), NetworkError> {
    let ret = unsafe { libc::ioctl(fd, request as _, ifr as *mut Ifreq) };
    if ret < 0 {
        return Err(NetworkError::CommandFailed {
            command: action.to_string(),
            stderr: io::Error::last_os_error().to_string(),
        });
    }
    Ok(())
}

/// Creates a tap device, brings it up, and assigns it `host_cidr`. Not
/// atomic across the underlying ioctls - if this fails partway through,
/// call `delete_tap` to clean up rather than retrying `create_tap`
/// directly (it doesn't check for a partially-created device).
pub fn create_tap(name: &str, host_cidr: &str) -> Result<(), NetworkError> {
    let (addr, netmask) = parse_cidr(host_cidr)?;

    // TUNSETIFF + TUNSETPERSIST, then close: matches what `ip tuntap
    // add` itself does under the hood - the device outlives this fd,
    // ready for Firecracker to open it separately at VM boot.
    let tun_fd = unsafe { libc::open(c"/dev/net/tun".as_ptr(), libc::O_RDWR) };
    if tun_fd < 0 {
        return Err(NetworkError::Io(io::Error::last_os_error()));
    }
    let result = (|| {
        let mut ifr = Ifreq::with_name(name)?;
        ifr.ifru.flags = IFF_TAP | IFF_NO_PI;
        ioctl_named(tun_fd, TUNSETIFF, &mut ifr, "TUNSETIFF")?;

        let ret = unsafe { libc::ioctl(tun_fd, TUNSETPERSIST as _, 1) };
        if ret < 0 {
            return Err(NetworkError::CommandFailed {
                command: "TUNSETPERSIST".to_string(),
                stderr: io::Error::last_os_error().to_string(),
            });
        }
        Ok(())
    })();
    unsafe { libc::close(tun_fd) };
    result?;

    set_flags(name, IFF_UP | IFF_RUNNING)?;
    set_sockaddr(name, libc::SIOCSIFADDR as libc::c_ulong, addr)?;
    set_sockaddr(name, libc::SIOCSIFNETMASK as libc::c_ulong, netmask)?;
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
    let _ = set_flags(name, 0);

    let tun_fd = unsafe { libc::open(c"/dev/net/tun".as_ptr(), libc::O_RDWR) };
    if tun_fd < 0 {
        return Err(NetworkError::Io(io::Error::last_os_error()));
    }
    let result = (|| {
        let mut ifr = Ifreq::with_name(name)?;
        ifr.ifru.flags = IFF_TAP | IFF_NO_PI;
        ioctl_named(tun_fd, TUNSETIFF, &mut ifr, "TUNSETIFF")?;

        // Un-persisting a device with no other open fd removes it
        // immediately on close, below.
        let ret = unsafe { libc::ioctl(tun_fd, TUNSETPERSIST as _, 0) };
        if ret < 0 {
            return Err(NetworkError::CommandFailed {
                command: "TUNSETPERSIST".to_string(),
                stderr: io::Error::last_os_error().to_string(),
            });
        }
        Ok(())
    })();
    unsafe { libc::close(tun_fd) };
    result
}

fn exists(name: &str) -> Result<bool, NetworkError> {
    let cname = std::ffi::CString::new(name)
        .map_err(|e| NetworkError::Io(io::Error::new(io::ErrorKind::InvalidInput, e)))?;
    let index = unsafe { libc::if_nametoindex(cname.as_ptr()) };
    Ok(index != 0)
}

fn set_flags(name: &str, flags: libc::c_short) -> Result<(), NetworkError> {
    let sock = unsafe { libc::socket(libc::AF_INET, libc::SOCK_DGRAM, 0) };
    if sock < 0 {
        return Err(NetworkError::Io(io::Error::last_os_error()));
    }
    let result = (|| {
        let mut ifr = Ifreq::with_name(name)?;
        ifr.ifru.flags = flags;
        ioctl_named(
            sock,
            libc::SIOCSIFFLAGS as libc::c_ulong,
            &mut ifr,
            "SIOCSIFFLAGS",
        )
    })();
    unsafe { libc::close(sock) };
    result
}

fn set_sockaddr(name: &str, request: libc::c_ulong, addr: Ipv4Addr) -> Result<(), NetworkError> {
    let sock = unsafe { libc::socket(libc::AF_INET, libc::SOCK_DGRAM, 0) };
    if sock < 0 {
        return Err(NetworkError::Io(io::Error::last_os_error()));
    }
    let result = (|| {
        let mut ifr = Ifreq::with_name(name)?;
        let mut sockaddr_in: libc::sockaddr_in = unsafe { mem::zeroed() };
        sockaddr_in.sin_family = libc::AF_INET as libc::sa_family_t;
        sockaddr_in.sin_addr.s_addr = u32::from_ne_bytes(addr.octets());
        ifr.ifru.addr_in = sockaddr_in;
        let action = if request == libc::SIOCSIFADDR as libc::c_ulong {
            "SIOCSIFADDR"
        } else {
            "SIOCSIFNETMASK"
        };
        ioctl_named(sock, request, &mut ifr, action)
    })();
    unsafe { libc::close(sock) };
    result
}

/// Parses a `/30`-style CIDR into its address and netmask, both needed
/// as separate `SIOCSIFADDR`/`SIOCSIFNETMASK` ioctls (there's no single
/// "set CIDR" ioctl at this level - that's what `ip address add` builds
/// on top of internally).
fn parse_cidr(cidr: &str) -> Result<(Ipv4Addr, Ipv4Addr), NetworkError> {
    let invalid = || {
        NetworkError::Io(io::Error::new(
            io::ErrorKind::InvalidInput,
            format!("'{cidr}' is not a valid IPv4 CIDR"),
        ))
    };
    let (addr_str, prefix_str) = cidr.split_once('/').ok_or_else(invalid)?;
    let addr: Ipv4Addr = addr_str.parse().map_err(|_| invalid())?;
    let prefix_len: u32 = prefix_str.parse().map_err(|_| invalid())?;
    if prefix_len > 32 {
        return Err(invalid());
    }
    let netmask_bits = if prefix_len == 0 {
        0
    } else {
        u32::MAX << (32 - prefix_len)
    };
    Ok((addr, Ipv4Addr::from(netmask_bits)))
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

    #[test]
    fn parse_cidr_splits_address_and_netmask() {
        let (addr, netmask) = parse_cidr("172.16.5.1/30").unwrap();
        assert_eq!(addr, Ipv4Addr::new(172, 16, 5, 1));
        assert_eq!(netmask, Ipv4Addr::new(255, 255, 255, 252));
    }

    #[test]
    fn parse_cidr_slash_zero_is_all_zero_netmask() {
        let (_, netmask) = parse_cidr("0.0.0.0/0").unwrap();
        assert_eq!(netmask, Ipv4Addr::new(0, 0, 0, 0));
    }

    #[test]
    fn parse_cidr_slash_32_is_all_ones_netmask() {
        let (_, netmask) = parse_cidr("10.0.0.1/32").unwrap();
        assert_eq!(netmask, Ipv4Addr::new(255, 255, 255, 255));
    }

    #[test]
    fn parse_cidr_rejects_missing_prefix() {
        assert!(parse_cidr("172.16.5.1").is_err());
    }

    #[test]
    fn parse_cidr_rejects_out_of_range_prefix() {
        assert!(parse_cidr("172.16.5.1/33").is_err());
    }

    #[test]
    fn parse_cidr_rejects_garbage_address() {
        assert!(parse_cidr("not-an-ip/30").is_err());
    }
}
