import control_plane/certs/gateway

/// The edge forwards to the guest side of the VM's tap device, which
/// node-agent derives from the node and VM ids (`network::tap_addresses`
/// in node-agent/src/network.rs). Worked by hand from that formula, so a
/// change on either side shows up here.
pub fn guest_addresses_match_node_agents_formula_test() {
  // "node-1": byte sum 516 -> 516 % 255 = 6 -> node slot 7.
  // "vm-1": byte sum 321 -> 321 % 64 = 1 -> 172.16.7.(1 * 4 + 2).
  assert gateway.guest_ip("node-1", "vm-1") == "172.16.7.6"
  // The slots wrap: never 172.16.0.x, never past .254.
  assert gateway.guest_ip("", "") == "172.16.1.2"
}
