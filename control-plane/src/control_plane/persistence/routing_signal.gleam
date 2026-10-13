//// A doorbell for the edge gateway: "something the edges route by just
//// changed". Rung by the persistence functions that change instances and
//// domains, so every path that does - a deploy, a hot upgrade, a rollback,
//// a restart, attaching a domain - reaches the edges within moments
//// without each of them knowing about edges.
////
//// It carries no data: the gateway re-reads the database (debounced) and
//// sends what differs. If the gateway isn't running, or the bell is missed,
//// nothing is lost - the gateway also looks on a timer.

/// Rings the bell. A no-op if no gateway is running.
@external(erlang, "control_plane_edge_gateway_ffi", "ring")
pub fn ring() -> Nil
