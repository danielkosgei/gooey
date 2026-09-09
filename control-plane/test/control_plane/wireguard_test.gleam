import control_plane/persistence/ids.{NodeId}
import control_plane/wireguard
import gleam/list
import gleam/string
import youid/uuid

pub fn overlay_ip_is_deterministic_for_the_same_node_test() {
  let node_id = NodeId(uuid.v4())
  assert wireguard.overlay_ip(3, node_id) == wireguard.overlay_ip(3, node_id)
}

pub fn overlay_ip_is_scoped_to_the_regions_slot_test() {
  let node_id = NodeId(uuid.v4())
  let ip = wireguard.overlay_ip(7, node_id)
  let assert Ok(octet) = list.last(string.split(ip, "."))
  assert ip == "10.100.7." <> octet
}

pub fn overlay_ip_differs_across_regions_for_the_same_node_test() {
  let node_id = NodeId(uuid.v4())
  assert wireguard.overlay_ip(1, node_id) != wireguard.overlay_ip(2, node_id)
}

pub fn overlay_ip_host_octet_avoids_reserved_values_test() {
  // Reserved-octet avoidance should hold for a spread of ids, not just
  // one lucky draw.
  let node_ids = [
    NodeId(uuid.v4()),
    NodeId(uuid.v4()),
    NodeId(uuid.v4()),
    NodeId(uuid.v4()),
    NodeId(uuid.v4()),
  ]

  list.each(node_ids, fn(node_id) {
    let ip = wireguard.overlay_ip(1, node_id)
    let assert Ok(octet) = list.last(string.split(ip, "."))
    assert octet != "0"
    assert octet != "255"
  })
}
