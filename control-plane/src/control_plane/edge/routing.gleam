//// What the edge proxies route by (docs/edge-routing.md): which hosts go to
//// which app, and which instances of that app are there to take requests.
//// Pure - the gateway builds a `View` from the database and sends the edges
//// what changed between two of them.
////
//// A **route** is `#(app id, port)`: the app, and the port its domains say
//// it listens on. Each route has its **targets**, one per instance the
//// scheduler knows of, in one of three states:
////
////   `Starting`  the instance is being booted and checked - it takes no
////               traffic yet
////   `Ready`     it is running (the scheduler's health check passed): it
////               takes new connections
////   `Draining`  a newer release took over - or its node is being drained -
////               it takes no new connections; the ones it has are left to
////               finish
////   `Unhealthy` its node is reported unreachable: nothing new goes to it,
////               what is in flight on it is moved elsewhere where it safely
////               can be, and it comes back (slowly) when the node does
////
//// An instance that has stopped or failed isn't a target at all.
////
//// The constructors compile to the terms the edge matches on (the wire
//// format is in `control_plane_edge_gateway_ffi.erl`): a `Target` is
//// `{target, Id, Node, Host, Port, State, Release}`.

import control_plane/persistence/instances
import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/string

pub type TargetState {
  Starting
  Ready
  Draining
  Unhealthy
}

/// What the control plane knows of a node's health, for routing.
pub type NodeHealth {
  /// Connected and answering.
  NodeHealthy
  /// Alive but being emptied (an operator's drain, or decommissioning): it
  /// takes no new connections, and the ones it has finish.
  NodeDraining
  /// Not reachable from the control plane.
  NodeUnhealthy
}

/// One instance of an app, as the edge sees it. `host` and `port` are
/// where to connect; `release` is the version it runs - which changes, with
/// nothing else, during a hot upgrade.
pub type Target {
  Target(
    id: String,
    node: String,
    host: String,
    port: Int,
    state: TargetState,
    release: Int,
  )
}

/// `#(app id, port)`.
pub type Route =
  #(String, Int)

/// Hosts -> their route, routes -> their targets.
pub type View {
  View(hosts: Dict(String, Route), routes: Dict(Route, List(Target)))
}

pub fn empty() -> View {
  View(hosts: dict.new(), routes: dict.new())
}

/// What `build` takes from the database: a domain attached to an app...
pub type DomainRoute {
  DomainRoute(domain: String, app_id: String, port: Int)
}

/// ...and an instance of an app, with the node it runs on and the
/// version of its release.
pub type Instance {
  Instance(
    app_id: String,
    id: String,
    node_id: String,
    mesh_ip: String,
    status: instances.InstanceStatus,
    release: Int,
    node_health: NodeHealth,
  )
}

/// Where an instance can be reached: given its place and the port its app
/// listens on, a host and port to connect to.
pub type Placement {
  Placement(node_id: String, instance_id: String, mesh_ip: String, port: Int)
}

pub type Resolve =
  fn(Placement) -> #(String, Int)

/// The routing view for these domains and instances. An app with a domain
/// but no live instances still has its route (empty), so a request for it
/// gets "no ready instance" rather than "no such app".
pub fn build(
  domains: List(DomainRoute),
  live: List(Instance),
  resolve: Resolve,
) -> View {
  let hosts =
    list.fold(domains, dict.new(), fn(acc, d) {
      dict.insert(acc, d.domain, #(d.app_id, d.port))
    })
  let routes =
    list.fold(domains, dict.new(), fn(acc, d) {
      let key = #(d.app_id, d.port)
      case dict.has_key(acc, key) {
        True -> acc
        False -> dict.insert(acc, key, targets(live, d.app_id, d.port, resolve))
      }
    })
  View(hosts:, routes:)
}

fn targets(
  live: List(Instance),
  app_id: String,
  port: Int,
  resolve: Resolve,
) -> List(Target) {
  list.filter_map(live, fn(i) {
    case i.app_id == app_id, target_state(i.status, i.node_health) {
      True, Some(state) -> {
        let #(host, target_port) =
          resolve(Placement(i.node_id, i.id, i.mesh_ip, port))
        Ok(Target(i.id, i.node_id, host, target_port, state, i.release))
      }
      _, _ -> Error(Nil)
    }
  })
}

/// An instance that is stopped or has failed isn't a target. A running one
/// is `Ready` only if its node is healthy: on an unreachable node it is
/// `Unhealthy`, on one being drained it is `Draining`. (A starting or
/// draining instance is that whatever its node's health: neither takes new
/// connections anyway, and a hot upgrade - which changes an instance's
/// release, not its node's health - is not a reason to move traffic.)
fn target_state(
  status: instances.InstanceStatus,
  node: NodeHealth,
) -> Option(TargetState) {
  case status, node {
    instances.Starting, _ -> Some(Starting)
    instances.Draining, _ -> Some(Draining)
    instances.Running, NodeHealthy -> Some(Ready)
    instances.Running, NodeDraining -> Some(Draining)
    instances.Running, NodeUnhealthy -> Some(Unhealthy)
    instances.Stopped, _ | instances.Failed, _ -> None
  }
}

// ------------------------------------------------------------------ diff

/// What changed between two views, as what the edges are told. Ordered so
/// that a request never lands on a half-applied change: targets for a new
/// route arrive before its hosts do, and hosts go before their route.
pub type Change {
  /// A route's whole target list (new, or different).
  RouteSet(route: Route, targets: List(Target))
  /// Hosts added (or pointed at another route) and removed.
  HostsChanged(added: List(#(String, Route)), removed: List(String))
  /// A route nothing points at any more.
  RouteGone(route: Route)
}

pub fn diff(old: View, new: View) -> List(Change) {
  let sets =
    dict.to_list(new.routes)
    |> list.sort(fn(a, b) { compare_route(a.0, b.0) })
    |> list.filter_map(fn(entry) {
      let #(route, targets) = entry
      case dict.get(old.routes, route) {
        Ok(before) if before == targets -> Error(Nil)
        _ -> Ok(RouteSet(route, targets))
      }
    })

  let added =
    dict.to_list(new.hosts)
    |> list.filter(fn(entry) { dict.get(old.hosts, entry.0) != Ok(entry.1) })
    |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
  let removed =
    dict.keys(old.hosts)
    |> list.filter(fn(host) { !dict.has_key(new.hosts, host) })
    |> list.sort(string.compare)
  let hosts = case added, removed {
    [], [] -> []
    _, _ -> [HostsChanged(added, removed)]
  }

  let gone =
    dict.keys(old.routes)
    |> list.filter(fn(route) { !dict.has_key(new.routes, route) })
    |> list.sort(compare_route)
    |> list.map(RouteGone)

  list.flatten([sets, hosts, gone])
}

fn compare_route(a: Route, b: Route) -> order.Order {
  case string.compare(a.0, b.0) {
    order.Eq -> int.compare(a.1, b.1)
    other -> other
  }
}

// ---------------------------------------------------------------- address

/// An instance's address on its node: the guest side of the VM's tap
/// device. Must match node-agent's `network::tap_addresses` - node-agent is
/// started with the registry's node id (`NODE_AGENT_NODE_ID`) and names
/// each VM after its instance id.
///
/// (Reaching it from an edge on another host additionally needs the mesh to
/// route the node's guest subnet - see docs/edge-routing.md §Reachability.)
pub fn guest_target(placement: Placement) -> #(String, Int) {
  #(guest_ip(placement.node_id, placement.instance_id), placement.port)
}

pub fn guest_ip(node_id: String, vm_id: String) -> String {
  let node_slot = 1 + byte_sum(node_id) % 255
  let vm_slot = byte_sum(vm_id) % 64
  "172.16." <> int.to_string(node_slot) <> "." <> int.to_string(vm_slot * 4 + 2)
}

fn byte_sum(text: String) -> Int {
  sum_bytes(bit_array.from_string(text), 0)
}

fn sum_bytes(bits: BitArray, acc: Int) -> Int {
  case bits {
    <<byte, rest:bytes>> -> sum_bytes(rest, acc + byte)
    _ -> acc
  }
}
