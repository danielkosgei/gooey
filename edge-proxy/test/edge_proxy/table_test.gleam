//// The routing table, target selection and affinity cookies, with no
//// sockets: host names, versioned updates (duplicate, out of order, from
//// another epoch), what each update amounts to for the targets, and the
//// pieces that decide where a request goes.

import edge_proxy/support.{type Target, Draining, Ready, Starting, Target}
import gleam/list
import gleam/option.{None, Some}
import gleam/string

fn t(id: String, state: support.TargetState, release: Int) -> Target {
  Target(id, "node-1", "10.0.0." <> id, 8080, state, release)
}

// ------------------------------------------------------------ host names

pub fn hosts_are_lowercased_and_stripped_of_port_and_trailing_dot_test() {
  assert norm_host("Shop.Example.COM") == Ok("shop.example.com")
  assert norm_host("shop.example.com:443") == Ok("shop.example.com")
  assert norm_host("shop.example.com.") == Ok("shop.example.com")
  assert norm_host("shop.example.com.:8443") == Ok("shop.example.com")
  assert norm_host("  shop.example.com ") == Ok("shop.example.com")
  // Already an A-label: browsers send punycode.
  assert norm_host("xn--bcher-kva.example") == Ok("xn--bcher-kva.example")
}

pub fn things_that_cannot_be_a_host_name_match_nothing_test() {
  assert norm_host("") == Error(Nil)
  assert norm_host(".") == Error(Nil)
  assert norm_host("a..b") == Error(Nil)
  assert norm_host("shop.example.com:") == Error(Nil)
  assert norm_host("shop.example.com:abc") == Error(Nil)
  assert norm_host("shop.example.com:80:80") == Error(Nil)
  assert norm_host("sh op.example.com") == Error(Nil)
  assert norm_host("shop.example.com/x") == Error(Nil)
  // IP literals are never an app's name.
  assert norm_host("127.0.0.1") == Error(Nil)
  assert norm_host("[::1]") == Error(Nil)
  assert norm_host("[::1]:443") == Error(Nil)
  // Not ASCII: a client must send the A-label.
  assert norm_host("bücher.example") == Error(Nil)
  assert norm_host(string.repeat("a", 254)) == Error(Nil)
}

// ------------------------------------------------------ a full snapshot

pub fn a_snapshot_installs_hosts_and_targets_and_replaces_what_was_there_test() {
  fresh_store()
  assert replace(
      1,
      [#("shop.example.com", "shop", 8080), #("blog.example.com", "blog", 8080)],
      [
        #("shop", 8080, 5, [t("1", Ready, 1), t("2", Starting, 1)]),
        #("blog", 8080, 2, [t("3", Ready, 1)]),
      ],
    )
    == ["added:1", "added:2", "added:3"]
  assert lookup("shop.example.com")
    == Ok(#("shop", 8080, [#("1", "ready"), #("2", "starting")]))
  assert lookup("nobody.example.com") == Error(Nil)

  // The next snapshot is the whole truth: blog is gone, shop lost target 2.
  assert replace(1, [#("shop.example.com", "shop", 8080)], [
      #("shop", 8080, 6, [t("1", Ready, 1)]),
    ])
    == ["removed:2", "removed:3"]
  assert lookup("blog.example.com") == Error(Nil)
  assert lookup("shop.example.com") == Ok(#("shop", 8080, [#("1", "ready")]))
}

/// Every periodic resync replaces the whole table. Requests arriving while
/// that happens must still find their host: replacing is not "clear, then
/// refill".
pub fn replacing_the_whole_table_never_shows_readers_a_gap_test() {
  fresh_store()
  assert replace_race() == 0
}

// -------------------------------------------------- versioned updates

pub fn an_update_applies_once_and_older_or_repeated_ones_change_nothing_test() {
  fresh_store()
  let _ =
    replace(1, [#("shop.example.com", "shop", 8080)], [
      #("shop", 8080, 10, [t("1", Ready, 1)]),
    ])

  // Newer: applies.
  assert apply_group(1, "shop", 8080, 11, [t("1", Ready, 1), t("2", Ready, 1)])
    == #("applied", ["added:2"])
  // The same version again (a duplicate delivery): nothing.
  assert apply_group(1, "shop", 8080, 11, [t("1", Ready, 1), t("2", Ready, 1)])
    == #("stale", [])
  // An older one arriving late: it must not undo the newer.
  assert apply_group(1, "shop", 8080, 10, [t("1", Ready, 1)]) == #("stale", [])
  assert apply_group(1, "shop", 8080, 3, []) == #("stale", [])
  assert lookup("shop.example.com")
    == Ok(#("shop", 8080, [#("1", "ready"), #("2", "ready")]))

  // One from another epoch (a control plane that has since restarted) is
  // not ours to apply, whatever its sequence number.
  assert apply_group(2, "shop", 8080, 99, [t("9", Ready, 1)]) == #("stale", [])
}

pub fn hosts_and_group_removals_are_versioned_too_test() {
  fresh_store()
  let _ =
    replace(1, [#("shop.example.com", "shop", 8080)], [
      #("shop", 8080, 4, [t("1", Ready, 1)]),
    ])
  // Hosts: version 0 came with the snapshot.
  assert apply_hosts(1, 1, [#("blog.example.com", "shop", 8080)], [])
    == "applied"
  assert apply_hosts(1, 1, [#("other.example.com", "shop", 8080)], [])
    == "stale"
  assert apply_hosts(1, 2, [], ["shop.example.com"]) == "applied"
  assert lookup("shop.example.com") == Error(Nil)
  assert lookup("blog.example.com") == Ok(#("shop", 8080, [#("1", "ready")]))

  // A group removed at an older version than the table holds stays.
  assert remove_group(1, "shop", 8080, 4) == #("stale", [])
  assert remove_group(1, "shop", 8080, 5) == #("applied", ["removed:1"])
}

// ------------------------------------------------- what an update means

pub fn a_new_instance_starts_then_becomes_ready_then_the_old_one_drains_test() {
  fresh_store()
  let _ =
    replace(1, [#("shop.example.com", "shop", 8080)], [
      #("shop", 8080, 1, [t("old", Ready, 1)]),
    ])

  // A cold deploy, as the control plane reports it.
  assert apply_group(1, "shop", 8080, 2, [
      t("old", Ready, 1),
      t("new", Starting, 2),
    ])
    == #("applied", ["added:new"])
  assert apply_group(1, "shop", 8080, 3, [
      t("old", Ready, 1),
      t("new", Ready, 2),
    ])
    == #("applied", ["state:starting>ready:new"])
  assert apply_group(1, "shop", 8080, 4, [
      t("old", Draining, 1),
      t("new", Ready, 2),
    ])
    == #("applied", ["state:ready>draining:old"])
  assert apply_group(1, "shop", 8080, 5, [t("new", Ready, 2)])
    == #("applied", ["removed:old"])
}

/// A hot upgrade keeps the instance and changes the release it runs. For
/// the table that is an update to one target - never a removal and re-add,
/// which would be seen as the instance leaving.
pub fn a_hot_upgrade_updates_the_target_and_never_removes_it_test() {
  fresh_store()
  let _ =
    replace(1, [#("shop.example.com", "shop", 8080)], [
      #("shop", 8080, 1, [t("a", Ready, 1), t("b", Ready, 1)]),
    ])

  assert apply_group(1, "shop", 8080, 2, [t("a", Ready, 2), t("b", Ready, 1)])
    == #("applied", ["updated:a"])
  assert apply_group(1, "shop", 8080, 3, [t("a", Ready, 2), t("b", Ready, 2)])
    == #("applied", ["updated:b"])
  // A rollback is just the same transition the other way.
  assert apply_group(1, "shop", 8080, 4, [t("a", Ready, 1), t("b", Ready, 2)])
    == #("applied", ["updated:a"])
  // And the same list again is no change at all.
  assert apply_group(1, "shop", 8080, 5, [t("a", Ready, 1), t("b", Ready, 2)])
    == #("applied", [])
}

pub fn a_draining_instance_the_edge_never_had_is_not_added_test() {
  fresh_store()
  let _ =
    replace(1, [#("shop.example.com", "shop", 8080)], [
      #("shop", 8080, 1, [t("1", Ready, 1)]),
    ])
  // Nothing to drain, and not something to route to.
  assert apply_group(1, "shop", 8080, 2, [
      t("1", Ready, 1),
      t("gone", Draining, 1),
    ])
    == #("applied", [])
  assert lookup("shop.example.com") == Ok(#("shop", 8080, [#("1", "ready")]))
}

pub fn a_drained_instance_stays_gone_while_the_control_plane_still_lists_it_test() {
  fresh_store()
  let _ =
    replace(1, [#("shop.example.com", "shop", 8080)], [
      #("shop", 8080, 1, [t("old", Ready, 1), t("new", Ready, 2)]),
    ])
  let assert #("applied", ["state:ready>draining:old"]) =
    apply_group(1, "shop", 8080, 2, [t("old", Draining, 1), t("new", Ready, 2)])

  // The edge finishes draining it (no connections left)...
  assert drop_target("shop", 8080, "old") == ["removed:old"]
  // ...and the control plane, which never stops it, keeps saying draining.
  assert apply_group(1, "shop", 8080, 3, [
      t("old", Draining, 1),
      t("new", Ready, 2),
    ])
    == #("applied", [])
  assert lookup("shop.example.com") == Ok(#("shop", 8080, [#("new", "ready")]))
}

pub fn an_app_with_no_instances_left_is_an_empty_route_not_an_unknown_host_test() {
  fresh_store()
  let _ =
    replace(1, [#("shop.example.com", "shop", 8080)], [
      #("shop", 8080, 1, [t("1", Ready, 1)]),
    ])
  let _ = apply_group(1, "shop", 8080, 2, [])
  // 503 (the app exists, nothing is serving), not 404.
  assert lookup("shop.example.com") == Ok(#("shop", 8080, []))
}

// ------------------------------------------------------------ selection

pub fn only_ready_targets_are_ever_picked_test() {
  let targets = [t("1", Starting, 1), t("2", Ready, 1), t("3", Draining, 1)]
  list.each(list.repeat(Nil, 10), fn(_) {
    assert pick("shop", 8080, targets, None) == Ok("2")
  })
  assert pick("shop", 8080, [t("1", Starting, 1), t("3", Draining, 1)], None)
    == Error("no_ready")
  assert pick("shop", 8080, [], None) == Error("no_ready")
}

pub fn ready_targets_share_requests_evenly_and_each_route_has_its_own_turn_test() {
  fresh_store()
  let targets = [t("1", Ready, 1), t("2", Ready, 1), t("3", Ready, 1)]
  let picks =
    list.map(list.repeat(Nil, 30), fn(_) {
      let assert Ok(id) = pick("shop", 8080, targets, None)
      id
    })
  list.each(["1", "2", "3"], fn(id) {
    assert list.count(picks, fn(p) { p == id }) == 10
  })
  // Another route's counter is its own: its first pick is its first target.
  assert pick("blog", 8080, targets, None) == Ok("2")
}

pub fn a_pin_is_honoured_only_while_its_target_is_ready_test() {
  fresh_store()
  let targets = [t("1", Ready, 1), t("2", Ready, 1), t("3", Draining, 1)]
  list.each(list.repeat(Nil, 6), fn(_) {
    assert pick("shop", 8080, targets, Some("2")) == Ok("2")
  })
  // Draining, unknown or not ready: the pin is dropped, the request is
  // routed like any other.
  let assert Ok(id) = pick("shop", 8080, targets, Some("3"))
  assert id == "1" || id == "2"
  let assert Ok(id) = pick("shop", 8080, targets, Some("nobody"))
  assert id == "1" || id == "2"
}

// ------------------------------------------------------------- affinity

const secret = "a-shared-affinity-secret-0123456789"

pub fn a_cookie_pins_to_the_target_it_was_made_for_test() {
  let targets = [t("1", Ready, 1), t("2", Ready, 1)]
  let token = token("shop", 8080, "2", secret)
  set_secret(secret)

  assert pin([#("gooey_affinity", token)], "shop", 8080, targets) == Some("2")
  // Among other cookies, and repeated.
  assert pin(
      [#("a", "b"), #("gooey_affinity", "junk"), #("gooey_affinity", token)],
      "shop",
      8080,
      targets,
    )
    == Some("2")
  // Opaque: a fixed-size keyed hash, with nothing of the target's id or
  // address in it.
  assert string.length(token) == 24
  assert !string.contains(token, "10.0.0")
}

pub fn a_cookie_cannot_be_forged_or_moved_test() {
  let targets = [t("1", Ready, 1), t("2", Ready, 1)]
  set_secret(secret)
  let good = token("shop", 8080, "2", secret)

  // Tampered, truncated, extended, empty.
  assert pin([#("gooey_affinity", flip(good))], "shop", 8080, targets) == None
  assert pin(
      [#("gooey_affinity", string.drop_end(good, 1))],
      "shop",
      8080,
      targets,
    )
    == None
  assert pin([#("gooey_affinity", good <> "x")], "shop", 8080, targets) == None
  assert pin([#("gooey_affinity", "")], "shop", 8080, targets) == None
  // Made with someone else's secret.
  assert pin(
      [
        #(
          "gooey_affinity",
          token("shop", 8080, "2", "another-secret-entirely-0123456"),
        ),
      ],
      "shop",
      8080,
      targets,
    )
    == None
  // A valid cookie for another route's target of the same id doesn't pin
  // here: it names the route too.
  assert pin(
      [#("gooey_affinity", token("blog", 8080, "2", secret))],
      "shop",
      8080,
      targets,
    )
    == None
  assert pin(
      [#("gooey_affinity", token("shop", 9090, "2", secret))],
      "shop",
      8080,
      targets,
    )
    == None
  // A cookie naming a target that isn't ready (or exists) pins nothing.
  assert pin([#("gooey_affinity", good)], "shop", 8080, [
      t("1", Ready, 1),
      t("2", Draining, 1),
    ])
    == None
}

fn flip(token: String) -> String {
  case string.pop_grapheme(token) {
    Ok(#("A", rest)) -> "B" <> rest
    Ok(#(_, rest)) -> "A" <> rest
    Error(Nil) -> token
  }
}

// ------------------------------------------------------------- bindings

@external(erlang, "edge_proxy_test_ffi", "fresh_store")
fn fresh_store() -> Nil

@external(erlang, "edge_proxy_test_ffi", "norm_host")
fn norm_host(host: String) -> Result(String, Nil)

@external(erlang, "edge_proxy_test_ffi", "t_replace")
fn replace(
  epoch: Int,
  hosts: List(#(String, String, Int)),
  groups: List(#(String, Int, Int, List(Target))),
) -> List(String)

@external(erlang, "edge_proxy_test_ffi", "t_group")
fn apply_group(
  epoch: Int,
  app: String,
  port: Int,
  seq: Int,
  targets: List(Target),
) -> #(String, List(String))

@external(erlang, "edge_proxy_test_ffi", "t_remove_group")
fn remove_group(
  epoch: Int,
  app: String,
  port: Int,
  seq: Int,
) -> #(String, List(String))

@external(erlang, "edge_proxy_test_ffi", "t_hosts")
fn apply_hosts(
  epoch: Int,
  seq: Int,
  added: List(#(String, String, Int)),
  removed: List(String),
) -> String

@external(erlang, "edge_proxy_test_ffi", "t_drop")
fn drop_target(app: String, port: Int, id: String) -> List(String)

@external(erlang, "edge_proxy_test_ffi", "t_lookup")
fn lookup(host: String) -> Result(#(String, Int, List(#(String, String))), Nil)

@external(erlang, "edge_proxy_test_ffi", "t_pick")
fn pick(
  app: String,
  port: Int,
  targets: List(Target),
  pin: option.Option(String),
) -> Result(String, String)

@external(erlang, "edge_proxy_test_ffi", "t_pin")
fn pin(
  cookies: List(#(String, String)),
  app: String,
  port: Int,
  targets: List(Target),
) -> option.Option(String)

@external(erlang, "edge_proxy_test_ffi", "t_token")
fn token(app: String, port: Int, id: String, secret: String) -> String

@external(erlang, "edge_proxy_test_ffi", "set_affinity_secret")
fn set_secret(secret: String) -> Nil

@external(erlang, "edge_proxy_test_ffi", "t_replace_race")
fn replace_race() -> Int
