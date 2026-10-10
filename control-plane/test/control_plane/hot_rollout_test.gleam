//// The control-plane side of automatic rollback (`hot_rollout.gleam`):
//// real Postgres, the real `node_agent_client` over real HTTP, and a
//// scripted stand-in for node-agent (`fake_node_agent.erl`) playing what
//// a node reports. The node-side decisions themselves are covered against
//// real nodes by `hot_upgrade_rollback_test`.

import control_plane/build/artifact_storage
import control_plane/deploy/node_agent_client
import control_plane/hot_rollout
import control_plane/hot_upgrade
import control_plane/persistence/fixtures
import control_plane/persistence/hot_deploys.{type HotDeploy}
import control_plane/persistence/hot_upgrade_attempts
import control_plane/persistence/hot_upgrade_events
import control_plane/persistence/ids
import control_plane/persistence/instances
import control_plane/persistence/placements
import control_plane/persistence/test_support.{with_db}
import gleam/erlang/process.{type Subject}
import gleam/json
import gleam/list
import gleam/option.{Some}
import gleam/string
import pog

// ---------------------------------------------------------------- scenarios

pub fn a_healthy_rollout_is_committed_and_the_placement_advances_test() {
  use db <- with_db()
  let env = setup(db, 1, Ok(Nil))
  let assert [instance] = env.instances
  let vm = vm_path(instance)
  upgrade_starts(env, vm)
  script(env, "GET", vm <> "/hot-upgrade", [
    progress("in_progress", "1.0.1", ["installed ms=6"]),
    progress("in_progress", "1.0.1", [
      "installed ms=6",
      "soaking window_ms=60000",
    ]),
    progress("permanent", "1.0.1", [
      "installed ms=6", "soaking window_ms=60000", "health_passed ms=60001",
      "permanent total_ms=60100",
    ]),
  ])

  let assert Ok(outcome) = hot_rollout.continue(env.deps, env.deploy)

  assert outcome.deploy.status == hot_upgrade_attempts.Permanent
  assert outcome.placement_advanced
  let assert [attempt] = outcome.attempts
  assert attempt.status == hot_upgrade_attempts.Permanent
  assert release_of(db, instance) == env.new_release
  let assert Ok(placement) = placements.get_by_id(db, env.deploy.placement_id)
  assert placement.desired_release_id == env.new_release
  assert phases(db, attempt)
    == ["installed", "soaking", "health_passed", "permanent"]
  let assert Ok(#("POST", _, body)) =
    list.find(requests(env), fn(r) { r.0 == "POST" })
  assert string.contains(body, "\"current_vsn\":\"1.0.0\"")
  assert string.contains(body, "\"new_vsn\":\"1.0.1\"")
}

pub fn a_rollback_on_the_node_is_recorded_and_the_release_marked_bad_test() {
  use db <- with_db()
  let env = setup(db, 1, Ok(Nil))
  let assert [instance] = env.instances
  let vm = vm_path(instance)
  upgrade_starts(env, vm)
  script(env, "GET", vm <> "/hot-upgrade", [
    progress("in_progress", "1.0.1", [
      "installed ms=6",
      "soaking window_ms=60000",
    ]),
    #(
      200,
      progress_json(
        "rolled_back",
        "1.0.1",
        "[{crash_loop,{restarts,5,10000}}]",
        [
          "installed ms=6", "soaking window_ms=60000",
          "health_failed [{crash_loop,{restarts,5,10000}}]",
          "rollback_started releases=[]", "rolled_back survivors=0",
        ],
      ),
    ),
  ])

  let assert Ok(outcome) = hot_rollout.continue(env.deps, env.deploy)

  assert outcome.deploy.status == hot_upgrade_attempts.RolledBack
  let assert Some(reason) = outcome.deploy.reason
  assert string.contains(reason, "crash_loop")
  assert !outcome.placement_advanced
  let assert [attempt] = outcome.attempts
  assert attempt.status == hot_upgrade_attempts.RolledBack
  assert release_of(db, instance) == env.old_release
  // Never retried automatically, and a cooldown before the next rollout.
  assert hot_deploys.failed_rollouts_to(
      db,
      env.deploy.placement_id,
      env.deploy.to_release_id,
    )
    == Ok(1)
  assert hot_deploys.recent_rollbacks(db, env.deploy.placement_id, 600) == Ok(1)
}

pub fn a_node_that_went_away_is_restarted_on_the_old_release_test() {
  use db <- with_db()
  let env = setup(db, 1, Ok(Nil))
  let assert [instance] = env.instances
  let vm = vm_path(instance)
  upgrade_starts(env, vm)
  script(env, "GET", vm <> "/hot-upgrade", [
    #(
      200,
      progress_json("lost", "1.0.1", "closed after 2 event(s)", [
        "installed ms=6", "soaking window_ms=60000",
      ]),
    ),
  ])
  script(env, "GET", vm, [vm_status(instance, "stopped")])

  let assert Ok(outcome) = hot_rollout.continue(env.deps, env.deploy)

  assert process.receive(env.restarts, 1000)
    == Ok(ids.instance_id_to_string(instance.id))
  let assert [attempt] = outcome.attempts
  assert attempt.status == hot_upgrade_attempts.RolledBack
  let assert Some(detail) = attempt.detail
  assert string.contains(detail, "node went away")
  assert string.contains(detail, "restarted on the previous release")
  assert outcome.deploy.status == hot_upgrade_attempts.RolledBack
  assert release_of(db, instance) == env.old_release
}

/// The relay lost the guest, but the VM never stopped: OTP restarted the
/// node in place after a crash in `code_change`, faster than the guest
/// agent could reply (seen on a real VM). The guest's own STATUS settles
/// it - no VM restart, no alert.
pub fn a_node_restarted_in_place_is_not_restarted_again_test() {
  use db <- with_db()
  let env = setup(db, 1, Error("must not be called"))
  let assert [instance] = env.instances
  let vm = vm_path(instance)
  upgrade_starts(env, vm)
  script(env, "GET", vm <> "/hot-upgrade", [
    #(
      200,
      progress_json("lost", "1.0.1", "closed after 1 event(s)", [
        "install_failed_node_restarting {code_change_failed}",
      ]),
    ),
  ])
  script(env, "GET", vm, [vm_status(instance, "running")])
  script(env, "GET", vm <> "/release-status", [
    #(
      200,
      "{\"current\":\"1.0.0\",\"permanent\":\"1.0.0\",\"busy\":false,\"last\":\"1.0.1:in_progress\"}",
    ),
  ])

  let assert Ok(outcome) = hot_rollout.continue(env.deps, env.deploy)

  let assert [attempt] = outcome.attempts
  assert attempt.status == hot_upgrade_attempts.RolledBack
  assert outcome.deploy.status == hot_upgrade_attempts.RolledBack
  assert process.receive(env.restarts, 100) == Error(Nil)
  assert process.receive(env.alerts, 100) == Error(Nil)
}

pub fn a_failed_restart_is_rollback_failed_and_raises_the_alert_test() {
  use db <- with_db()
  let env = setup(db, 1, Error("no capacity"))
  let assert [instance] = env.instances
  let vm = vm_path(instance)
  upgrade_starts(env, vm)
  script(env, "GET", vm <> "/hot-upgrade", [
    #(
      200,
      progress_json(
        "failed",
        "1.0.1",
        "{needs_restart,{rollback_failed,x,[]}}",
        ["rollback_started releases=[]", "rollback_failed x"],
      ),
    ),
  ])
  script(env, "GET", vm, [vm_status(instance, "stopped")])

  let assert Ok(outcome) = hot_rollout.continue(env.deps, env.deploy)

  let assert Ok(alert) = process.receive(env.alerts, 1000)
  assert string.contains(alert, "no capacity")
  let assert [attempt] = outcome.attempts
  assert attempt.status == hot_upgrade_attempts.RollbackFailed
  assert outcome.deploy.status == hot_upgrade_attempts.RollbackFailed
}

/// Two instances: the first commits, the second rolls back - so the
/// rollout stops and the first is rolled back too.
pub fn one_failing_node_halts_the_rollout_and_reverts_the_committed_ones_test() {
  use db <- with_db()
  let env = setup(db, 2, Ok(Nil))
  // The rollout takes instances in the placement's listing order.
  let assert [first, second] = env.instances
  let first_vm = vm_path(first)
  let second_vm = vm_path(second)
  upgrade_starts(env, first_vm)
  script(env, "GET", first_vm <> "/hot-upgrade", [
    progress("permanent", "1.0.1", ["installed ms=6", "permanent total_ms=9"]),
    progress("permanent", "1.0.0", [
      "downgrade_started from=1.0.1 to=1.0.0", "rollback_installed ms=4",
      "permanent total_ms=900",
    ]),
  ])
  script(env, "POST", first_vm <> "/hot-downgrade", [accepted()])
  upgrade_starts(env, second_vm)
  script(env, "GET", second_vm <> "/hot-upgrade", [
    #(
      200,
      progress_json("rolled_back", "1.0.1", "[{app_stopped,rbapp}]", [
        "installed ms=6", "health_failed [{app_stopped,rbapp}]",
      ]),
    ),
  ])

  let assert Ok(outcome) = hot_rollout.continue(env.deps, env.deploy)

  assert outcome.deploy.status == hot_upgrade_attempts.RolledBack
  let assert Some(reason) = outcome.deploy.reason
  assert string.contains(reason, ids.instance_id_to_string(second.id))
  let assert Ok(first_attempt) =
    list.find(outcome.attempts, fn(a) { a.instance_id == first.id })
  assert first_attempt.status == hot_upgrade_attempts.RolledBack
  let assert Some(detail) = first_attempt.detail
  assert string.contains(detail, "rollout halted")
  assert release_of(db, first) == env.old_release
  assert release_of(db, second) == env.old_release
  let assert Ok(#(_, _, downgrade)) =
    list.find(requests(env), fn(r) { r.1 == first_vm <> "/hot-downgrade" })
  assert string.contains(downgrade, "\"target_vsn\":\"1.0.0\"")
  // The downgrade's own steps are recorded after the upgrade's.
  assert phases(db, first_attempt)
    == [
      "installed",
      "permanent",
      "downgrade_started",
      "rollback_installed",
      "permanent",
    ]
}

/// A control-plane restart left an attempt mid-soak: `continue` follows
/// node-agent's session from where the stored events end.
pub fn a_rollout_left_mid_soak_is_resumed_test() {
  use db <- with_db()
  let env = setup(db, 1, Ok(Nil))
  let assert [instance] = env.instances
  let attempt =
    in_flight_attempt(env, instance, [
      "installed ms=6",
      "soaking window_ms=60000",
    ])
  script(env, "GET", vm_path(instance) <> "/hot-upgrade", [
    progress("permanent", "1.0.1", [
      "installed ms=6", "soaking window_ms=60000", "health_passed ms=60001",
      "permanent total_ms=60100",
    ]),
  ])

  let assert Ok(outcome) = hot_rollout.continue(env.deps, env.deploy)

  assert outcome.deploy.status == hot_upgrade_attempts.Permanent
  assert phases(db, attempt)
    == ["installed", "soaking", "health_passed", "permanent"]
  assert release_of(db, instance) == env.new_release
}

/// node-agent restarted too (no session): the guest's own STATUS says the
/// node never finished the upgrade - it restarted mid-soak, on 1.0.0.
pub fn a_resumed_rollout_asks_the_guest_when_node_agent_lost_the_session_test() {
  use db <- with_db()
  let env = setup(db, 1, Ok(Nil))
  let assert [instance] = env.instances
  let _ = in_flight_attempt(env, instance, ["installed ms=6"])
  script(env, "GET", vm_path(instance) <> "/release-status", [
    #(
      200,
      "{\"current\":\"1.0.0\",\"permanent\":\"1.0.0\",\"busy\":false,\"last\":\"1.0.1:in_progress\"}",
    ),
  ])

  let assert Ok(outcome) = hot_rollout.continue(env.deps, env.deploy)

  let assert [attempt] = outcome.attempts
  assert attempt.status == hot_upgrade_attempts.RolledBack
  let assert Some(detail) = attempt.detail
  assert string.contains(detail, "restarted mid-upgrade")
  assert outcome.deploy.status == hot_upgrade_attempts.RolledBack
}

pub fn only_one_rollout_per_placement_is_active_at_a_time_test() {
  use db <- with_db()
  let env = setup(db, 1, Ok(Nil))

  // (Last statement: the failed insert aborts the test's transaction.)
  assert hot_deploys.create(db, new_deploy(env.deploy))
    == Error(hot_deploys.AlreadyActive)
}

pub fn a_new_rollout_may_start_once_the_last_one_ended_test() {
  use db <- with_db()
  let env = setup(db, 1, Ok(Nil))

  let assert Ok(_) =
    hot_deploys.update_status(
      db,
      env.deploy.id,
      hot_upgrade_attempts.Permanent,
      "",
    )
  let assert Ok(_) = hot_deploys.create(db, new_deploy(env.deploy))
  Nil
}

/// `hot_upgrade.may_start`: the lock, the cooldown after a rollback, and
/// never automatically retrying a release that already rolled back.
pub fn a_rolled_back_release_is_not_retried_without_force_test() {
  use db <- with_db()
  let env = setup(db, 1, Ok(Nil))
  let deps = upgrade_deps(db, 0)
  let assert Ok(placement) = placements.get_by_id(db, env.deploy.placement_id)

  // Active rollout: the lock.
  assert hot_upgrade.may_start(deps, placement, env.new_release, False)
    == Error(hot_upgrade.RolloutInProgress)

  let assert Ok(_) =
    hot_deploys.update_status(
      db,
      env.deploy.id,
      hot_upgrade_attempts.RolledBack,
      "crash loop",
    )
  // Rolled back: not again automatically - but deliberately, yes.
  assert hot_upgrade.may_start(deps, placement, env.new_release, False)
    == Error(hot_upgrade.ReleaseRolledBackBefore)
  assert hot_upgrade.may_start(deps, placement, env.new_release, True)
    == Ok(Nil)
  // A different release is fine.
  assert hot_upgrade.may_start(deps, placement, env.old_release, False)
    == Ok(Nil)

  // Within the cooldown, nothing starts at all.
  let cooling = upgrade_deps(db, 600)
  assert hot_upgrade.may_start(cooling, placement, env.old_release, True)
    == Error(hot_upgrade.InCooldown)
}

// ------------------------------------------------------------------ harness

type Env {
  Env(
    deps: hot_rollout.RolloutDeps,
    deploy: HotDeploy,
    instances: List(instances.Instance),
    old_release: ids.ReleaseId,
    new_release: ids.ReleaseId,
    agent: Agent,
    restarts: Subject(String),
    alerts: Subject(String),
  )
}

type Agent

fn setup(
  db: pog.Connection,
  count: Int,
  restart_result: Result(Nil, String),
) -> Env {
  let app = fixtures.application(db)
  let region = fixtures.region(db)
  let node = fixtures.node(db, region, "hot-rollout@node", "cookie")
  let old = fixtures.release(db, app)
  let new = fixtures.release(db, app)
  let assert Ok(placement) =
    placements.upsert(db, app.id, region.id, old.id, count)
  list.repeat(Nil, count)
  |> list.each(fn(_) {
    let assert Ok(instance) =
      instances.create(db, placement.id, node.id, old.id)
    let assert Ok(_) =
      instances.update_status(db, instance.id, instances.Running)
    Nil
  })
  let assert Ok(listed) = instances.list_for_placement(db, placement.id)
  let assert Ok(deploy) =
    hot_deploys.create(
      db,
      hot_deploys.NewHotDeploy(
        placement_id: placement.id,
        from_release_id: old.id,
        to_release_id: new.id,
        release_app: "rbapp",
        from_vsn: "1.0.0",
        to_vsn: "1.0.1",
        package_source: "file:///packages/1.0.1.tar.gz",
        package_sha256: "00ff",
      ),
    )
  let #(port, agent) = agent_start()
  let restarts = process.new_subject()
  let alerts = process.new_subject()
  let deps =
    hot_rollout.RolloutDeps(
      db:,
      node_agent_client: fn(_node) {
        node_agent_client.client("127.0.0.1", port)
      },
      restart_instance: fn(instance: instances.Instance) {
        process.send(restarts, ids.instance_id_to_string(instance.id))
        restart_result
      },
      on_needs_cold_redeploy: fn(_instance, reason) {
        process.send(alerts, reason)
      },
      poll_interval_ms: 10,
      attempt_timeout_ms: 2000,
      vm_stop_timeout_ms: 500,
    )
  Env(deps, deploy, listed, old.id, new.id, agent, restarts, alerts)
}

/// Just enough of `hot_upgrade.Deps` for `may_start`, which only reads
/// the database and the cooldown.
fn upgrade_deps(db: pog.Connection, cooldown_seconds: Int) -> hot_upgrade.Deps {
  hot_upgrade.Deps(
    db:,
    storage: artifact_storage.StorageConfig("http://unused", "", "", "unused"),
    node_agent_client: fn(_node) { node_agent_client.client("127.0.0.1", 1) },
    package_url: hot_upgrade.default_package_url,
    guest_agent_source: "priv/guest_agent/gooey_upgrade_agent.erl",
    gate_config: hot_upgrade.default_gate_config(),
    on_needs_cold_redeploy: fn(_instance, _reason) { Nil },
    build_rootfs: fn(_dir, _out) { Ok(Nil) },
    rootfs_image_url: fn(_storage, key) { key },
    restart_instance: fn(_instance) { Ok(Nil) },
    rollback_cooldown_seconds: cooldown_seconds,
    poll_interval_ms: 10,
    attempt_timeout_ms: 1000,
    vm_stop_timeout_ms: 100,
  )
}

fn new_deploy(deploy: HotDeploy) -> hot_deploys.NewHotDeploy {
  hot_deploys.NewHotDeploy(
    placement_id: deploy.placement_id,
    from_release_id: deploy.from_release_id,
    to_release_id: deploy.to_release_id,
    release_app: deploy.release_app,
    from_vsn: deploy.from_vsn,
    to_vsn: deploy.to_vsn,
    package_source: deploy.package_source,
    package_sha256: deploy.package_sha256,
  )
}

/// An attempt a previous control plane started and left soaking, with the
/// events it had recorded.
fn in_flight_attempt(
  env: Env,
  instance: instances.Instance,
  events: List(String),
) -> hot_upgrade_attempts.Attempt {
  let db = env.deps.db
  let assert Ok(attempt) =
    hot_upgrade_attempts.create_for_deploy(
      db,
      instance.id,
      env.old_release,
      env.new_release,
      env.deploy.id,
    )
  let assert Ok(attempt) =
    hot_upgrade_attempts.update_status(
      db,
      attempt.id,
      hot_upgrade_attempts.Soaking,
      option.None,
    )
  list.index_map(events, fn(line, i) {
    let #(phase, detail) = hot_upgrade_events.parse_line(line)
    let assert Ok(_) =
      hot_upgrade_events.append(db, attempt.id, i + 1, phase, detail)
    Nil
  })
  let assert Ok(_) =
    hot_deploys.update_status(
      db,
      env.deploy.id,
      hot_upgrade_attempts.Soaking,
      "",
    )
  attempt
}

fn vm_path(instance: instances.Instance) -> String {
  "/vms/" <> ids.instance_id_to_string(instance.id)
}

fn upgrade_starts(env: Env, vm: String) -> Nil {
  script(env, "POST", vm <> "/hot-upgrade", [accepted()])
}

fn accepted() -> #(Int, String) {
  #(202, progress_json("in_progress", "", "", []))
}

fn progress(
  status: String,
  target: String,
  events: List(String),
) -> #(Int, String) {
  #(200, progress_json(status, target, "", events))
}

fn progress_json(
  status: String,
  target: String,
  detail: String,
  events: List(String),
) -> String {
  json.object([
    #("target_vsn", json.string(target)),
    #("status", json.string(status)),
    #("detail", json.string(detail)),
    #("events", json.array(events, json.string)),
  ])
  |> json.to_string
}

fn vm_status(instance: instances.Instance, status: String) -> #(Int, String) {
  #(
    200,
    json.object([
      #("id", json.string(ids.instance_id_to_string(instance.id))),
      #("status", json.string(status)),
    ])
      |> json.to_string,
  )
}

fn release_of(
  db: pog.Connection,
  instance: instances.Instance,
) -> ids.ReleaseId {
  let assert Ok(current) = instances.get_by_id(db, instance.id)
  current.release_id
}

fn phases(
  db: pog.Connection,
  attempt: hot_upgrade_attempts.Attempt,
) -> List(String) {
  let assert Ok(events) = hot_upgrade_events.list_for_attempt(db, attempt.id)
  list.map(events, fn(e) { e.phase })
}

fn script(
  env: Env,
  method: String,
  path: String,
  responses: List(#(Int, String)),
) {
  agent_script(env.agent, method, path, responses)
}

fn requests(env: Env) -> List(#(String, String, String)) {
  agent_requests(env.agent)
}

@external(erlang, "fake_node_agent", "start")
fn agent_start() -> #(Int, Agent)

@external(erlang, "fake_node_agent", "script")
fn agent_script(
  agent: Agent,
  method: String,
  path: String,
  responses: List(#(Int, String)),
) -> Nil

@external(erlang, "fake_node_agent", "requests")
fn agent_requests(agent: Agent) -> List(#(String, String, String))
