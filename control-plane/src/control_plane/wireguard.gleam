//// Pure domain logic for the WireGuard overlay mesh: deterministic
//// overlay-IP assignment. See docs/wireguard-mesh.md for the design -
//// this module deliberately holds no state and does no I/O, so the
//// address a node gets is reproducible from its id and region alone,
//// never a separately-tracked allocation that could drift or leak.

import control_plane/persistence/ids.{type NodeId}
import gleam/bit_array
import gleam/int
import youid/uuid

/// The private range every region's /24 is carved out of. 10.100.0.0/16
/// tops out at 256 regions (one /24 each) - fine at today's node/region
/// counts, per the task's own "don't solve unbounded scale now" call;
/// see docs/wireguard-mesh.md for what full-mesh N^2 growth means too.
pub const overlay_cidr = "10.100.0.0/16"

/// Deterministically assigns an overlay IP within a region's /24 slot -
/// `10.100.<region_index>.<node_octet>` - so the address is a pure
/// function of `(region_index, node_id)` rather than separately-tracked
/// mutable allocation state that could drift from what's actually
/// configured on a node.
///
/// `region_index` comes from `regions.region_index` (a Postgres
/// `generated always as identity` column, starting at 1) and must be
/// 1-255 for this /16 to have room for it.
pub fn overlay_ip(region_index: Int, node_id: NodeId) -> String {
  let node_octet = node_octet_for(node_id)
  "10.100." <> int.to_string(region_index) <> "." <> int.to_string(node_octet)
}

/// Derives a stable 1-254 host octet from the node's id (never 0 or 255,
/// both reserved). Taking the UUID's last byte is deterministic and
/// carries the same birthday-paradox collision odds within one region's
/// 254 slots as picking random host bits would - the same tradeoff any
/// DHCP-less static assignment scheme accepts.
fn node_octet_for(node_id: NodeId) -> Int {
  let bytes = uuid.to_bit_array(node_id.uuid)
  let assert Ok(<<byte>>) = bit_array.slice(bytes, at: 15, take: 1)
    as "a Uuid's bit array representation is always exactly 16 bytes"
  1 + byte % 254
}
