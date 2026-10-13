//// The routing view: how the database's domains and instances become
//// routes with targets, and how two views differ - pure, no database.

import control_plane/edge/routing.{
  type Instance, DomainRoute, Draining, HostsChanged, Instance, NodeDraining,
  NodeHealthy, NodeUnhealthy, Placement, Ready, RouteGone, RouteSet, Starting,
  Target, Unhealthy, View,
}
import control_plane/persistence/instances
import gleam/dict
import gleam/list

/// A resolver that keeps the placement readable: `node/instance:port`.
fn resolve(p: routing.Placement) -> #(String, Int) {
  #(p.node_id <> "/" <> p.instance_id, p.port)
}

fn instance(
  app: String,
  id: String,
  status: instances.InstanceStatus,
  release: Int,
) -> Instance {
  Instance(app, id, "node-1", "10.100.0.1", status, release, NodeHealthy)
}

fn on_node(i: Instance, health: routing.NodeHealth) -> Instance {
  Instance(..i, node_health: health)
}

fn target(
  id: String,
  state: routing.TargetState,
  release: Int,
) -> routing.Target {
  Target(id, "node-1", "node-1/" <> id, 8080, state, release)
}

// ------------------------------------------------------------------ build

pub fn instances_become_targets_in_the_state_the_scheduler_gave_them_test() {
  let view =
    routing.build(
      [DomainRoute("shop.example.com", "shop", 8080)],
      [
        instance("shop", "a", instances.Starting, 1),
        instance("shop", "b", instances.Running, 1),
        instance("shop", "c", instances.Draining, 1),
        // Stopped and failed instances aren't there to route to or track.
        instance("shop", "d", instances.Stopped, 1),
        instance("shop", "e", instances.Failed, 1),
        // Another app's instances are another app's.
        instance("blog", "f", instances.Running, 1),
      ],
      resolve,
    )

  assert dict.get(view.hosts, "shop.example.com") == Ok(#("shop", 8080))
  assert dict.get(view.routes, #("shop", 8080))
    == Ok([
      target("a", Starting, 1),
      target("b", Ready, 1),
      target("c", Draining, 1),
    ])
  assert dict.size(view.routes) == 1
}

pub fn a_running_instance_follows_its_nodes_health_test() {
  let build = fn(health) {
    routing.build(
      [DomainRoute("shop.example.com", "shop", 8080)],
      [
        instance("shop", "run", instances.Running, 1) |> on_node(health),
        // A starting or draining instance is that whatever its node's
        // health: neither takes new connections anyway.
        instance("shop", "boot", instances.Starting, 1) |> on_node(health),
        instance("shop", "old", instances.Draining, 1) |> on_node(health),
        // A stopped one isn't a target on any node.
        instance("shop", "gone", instances.Stopped, 1) |> on_node(health),
      ],
      resolve,
    )
  }
  let states = fn(view: routing.View) {
    let assert Ok(targets) = dict.get(view.routes, #("shop", 8080))
    list.map(targets, fn(t) { #(t.id, t.state) })
  }

  assert states(build(NodeHealthy))
    == [#("run", Ready), #("boot", Starting), #("old", Draining)]
  // Unreachable: nothing new goes there, and the edge moves what's in
  // flight.
  assert states(build(NodeUnhealthy))
    == [#("run", Unhealthy), #("boot", Starting), #("old", Draining)]
  // Being drained: no new connections; the ones it has finish.
  assert states(build(NodeDraining))
    == [#("run", Draining), #("boot", Starting), #("old", Draining)]
}

pub fn a_node_going_down_and_coming_back_is_two_route_updates_test() {
  let host = [DomainRoute("shop.example.com", "shop", 8080)]
  let build = fn(health) {
    routing.build(
      host,
      [
        instance("shop", "a", instances.Running, 1),
        instance("shop", "b", instances.Running, 1) |> on_node(health),
      ],
      resolve,
    )
  }
  let up = build(NodeHealthy)
  let down = build(NodeUnhealthy)
  assert routing.diff(up, down)
    == [
      RouteSet(#("shop", 8080), [
        target("a", Ready, 1),
        target("b", Unhealthy, 1),
      ]),
    ]
  assert routing.diff(down, up)
    == [
      RouteSet(#("shop", 8080), [target("a", Ready, 1), target("b", Ready, 1)]),
    ]
  // Nothing about the target but its state moved: not a removal.
  assert routing.diff(down, down) == []
}

/// A hot upgrade changes an instance's release, not its node's health: it
/// must never look like a failure.
pub fn a_hot_upgrade_is_never_an_unhealthy_target_test() {
  let upgrading =
    routing.build(
      [DomainRoute("shop.example.com", "shop", 8080)],
      [instance("shop", "a", instances.Running, 2)],
      resolve,
    )
  let assert Ok([t]) = dict.get(upgrading.routes, #("shop", 8080))
  assert t.state == Ready
  assert t.release == 2
}

pub fn an_app_with_a_domain_but_no_instances_still_has_a_route_test() {
  let view =
    routing.build([DomainRoute("shop.example.com", "shop", 8080)], [], resolve)
  // So a request for it is "nothing is serving" (503), not "no such app".
  assert dict.get(view.routes, #("shop", 8080)) == Ok([])
}

pub fn domains_share_a_route_by_app_and_port_test() {
  let view =
    routing.build(
      [
        DomainRoute("shop.example.com", "shop", 8080),
        DomainRoute("www.shop.example.com", "shop", 8080),
        DomainRoute("admin.shop.example.com", "shop", 9000),
      ],
      [instance("shop", "a", instances.Running, 1)],
      resolve,
    )
  assert dict.size(view.hosts) == 3
  assert dict.size(view.routes) == 2
  // Each route's targets connect to the port of that route.
  assert dict.get(view.routes, #("shop", 9000))
    == Ok([Target("a", "node-1", "node-1/a", 9000, Ready, 1)])
}

pub fn the_release_version_is_carried_to_the_target_test() {
  let view =
    routing.build(
      [DomainRoute("shop.example.com", "shop", 8080)],
      [instance("shop", "a", instances.Running, 7)],
      resolve,
    )
  let assert Ok([Target(release: 7, ..)]) =
    dict.get(view.routes, #("shop", 8080))
}

pub fn guest_addresses_match_node_agents_formula_test() {
  // The edge connects to the guest side of the VM's tap device, which
  // node-agent derives from the node and VM ids (`network::tap_addresses`
  // in node-agent/src/network.rs). Worked by hand from that formula, so a
  // change on either side shows up here.
  // "node-1": byte sum 516 -> 516 % 255 = 6 -> node slot 7.
  // "vm-1": byte sum 321 -> 321 % 64 = 1 -> 172.16.7.(1 * 4 + 2).
  assert routing.guest_ip("node-1", "vm-1") == "172.16.7.6"
  // The slots wrap: never 172.16.0.x, never past .254.
  assert routing.guest_ip("", "") == "172.16.1.2"
  assert routing.guest_target(Placement("node-1", "vm-1", "10.100.0.1", 8080))
    == #("172.16.7.6", 8080)
}

// ------------------------------------------------------------------- diff

fn view(
  hosts: List(#(String, #(String, Int))),
  routes: List(#(#(String, Int), List(routing.Target))),
) -> routing.View {
  View(hosts: dict.from_list(hosts), routes: dict.from_list(routes))
}

pub fn identical_views_have_no_changes_test() {
  let v =
    view([#("shop.example.com", #("shop", 8080))], [
      #(#("shop", 8080), [target("a", Ready, 1)]),
    ])
  assert routing.diff(v, v) == []
  assert routing.diff(routing.empty(), routing.empty()) == []
}

pub fn a_cold_deploy_is_a_series_of_changes_to_one_route_test() {
  let host = [#("shop.example.com", #("shop", 8080))]
  let old = view(host, [#(#("shop", 8080), [target("old", Ready, 1)])])

  // The new instance appears (starting)...
  let starting =
    view(host, [
      #(#("shop", 8080), [target("old", Ready, 1), target("new", Starting, 2)]),
    ])
  assert routing.diff(old, starting)
    == [
      RouteSet(#("shop", 8080), [
        target("old", Ready, 1),
        target("new", Starting, 2),
      ]),
    ]

  // ...becomes ready, the old one drains, then it is gone.
  let ready =
    view(host, [
      #(#("shop", 8080), [target("old", Ready, 1), target("new", Ready, 2)]),
    ])
  assert list.length(routing.diff(starting, ready)) == 1
  let draining =
    view(host, [
      #(#("shop", 8080), [target("old", Draining, 1), target("new", Ready, 2)]),
    ])
  assert list.length(routing.diff(ready, draining)) == 1
  let finished = view(host, [#(#("shop", 8080), [target("new", Ready, 2)])])
  assert routing.diff(draining, finished)
    == [RouteSet(#("shop", 8080), [target("new", Ready, 2)])]
}

pub fn a_hot_upgrade_changes_only_the_release_of_the_same_target_test() {
  let host = [#("shop.example.com", #("shop", 8080))]
  let before = view(host, [#(#("shop", 8080), [target("a", Ready, 1)])])
  let after = view(host, [#(#("shop", 8080), [target("a", Ready, 2)])])
  // One route update, naming the same target: nothing says the instance
  // left.
  assert routing.diff(before, after)
    == [RouteSet(#("shop", 8080), [target("a", Ready, 2)])]
}

pub fn a_new_app_gets_its_targets_before_its_hosts_and_a_removed_one_loses_hosts_first_test() {
  let shop = #(#("shop", 8080), [target("a", Ready, 1)])
  let blog = #(#("blog", 8080), [target("b", Ready, 1)])
  let shop_host = #("shop.example.com", #("shop", 8080))
  let blog_host = #("blog.example.com", #("blog", 8080))

  // Attached: the route is told first, so the host never points at nothing.
  assert routing.diff(
      view([shop_host], [shop]),
      view([shop_host, blog_host], [shop, blog]),
    )
    == [
      RouteSet(#("blog", 8080), [target("b", Ready, 1)]),
      HostsChanged([#("blog.example.com", #("blog", 8080))], []),
    ]

  // Detached: the host goes first, so it never points at a missing route.
  assert routing.diff(
      view([shop_host, blog_host], [shop, blog]),
      view([shop_host], [shop]),
    )
    == [HostsChanged([], ["blog.example.com"]), RouteGone(#("blog", 8080))]
}

pub fn moving_a_host_to_another_app_is_a_host_change_test() {
  let shop = #(#("shop", 8080), [target("a", Ready, 1)])
  let blog = #(#("blog", 8080), [target("b", Ready, 1)])
  assert routing.diff(
      view([#("x.example.com", #("shop", 8080))], [shop, blog]),
      view([#("x.example.com", #("blog", 8080))], [shop, blog]),
    )
    == [HostsChanged([#("x.example.com", #("blog", 8080))], [])]
}
