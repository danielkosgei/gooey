//// What the edges are told (`edge/gateway.gleam` pushes these to every
//// subscribed edge node; the wire format is in
//// `control_plane_edge_gateway_ffi.erl`): certificates and HTTP-01 answers,
//// and the routing table.
////
//// Routing messages carry the gateway's `epoch` (it changes when the
//// gateway restarts) and a sequence number, per route (and for the host
//// list), that only goes up within an epoch: an edge drops an update that
//// isn't newer than what it has, so a duplicate or a late one changes
//// nothing, and applies a snapshot unconditionally.

import control_plane/edge/routing.{type Target}

pub type EdgeEvent {
  CertIssued(domain: String, chain_pem: String, key_der: BitArray)
  CertRemoved(domain: String)
  ChallengeAdded(token: String, key_authorization: String)
  ChallengeRemoved(token: String)
  /// The whole routing table: hosts as `#(host, app id, port)` and routes as
  /// `#(app id, port, sequence, targets)`. What the edge has is replaced by
  /// exactly this.
  RoutesSnapshot(
    epoch: Int,
    hosts: List(#(String, String, Int)),
    routes: List(#(String, Int, Int, List(Target))),
  )
  /// One route's whole target list, at `sequence`.
  RouteChanged(
    epoch: Int,
    app_id: String,
    port: Int,
    sequence: Int,
    targets: List(Target),
  )
  RouteGone(epoch: Int, app_id: String, port: Int, sequence: Int)
  /// Hosts added (or moved to another route) and removed, at `sequence` of
  /// the host list.
  HostsChanged(
    epoch: Int,
    sequence: Int,
    added: List(#(String, String, Int)),
    removed: List(String),
  )
}
