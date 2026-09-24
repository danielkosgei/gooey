//// Automatic rollback for hot upgrades, control-plane side: drives a hot
//// rollout (a `hot_deploys` row) across a placement's instances, one at a
//// time, through
////
////     upgrading -> soaking -> committed (permanent)
////                         \-> rolling_back -> rolled_back | rollback_failed
////
//// persisting every step, so the same `continue` call both starts a
//// rollout and resumes one a control-plane restart left mid-way.
////
//// The decision to roll a node back is the node's own (the guest agent
//// watches the soak window and reverts in place - see
//// `priv/guest_agent/gooey_upgrade_gate.erl`): it sits next to the code
//// it judges, and a partition between it and the control plane must not
//// change the outcome. This module follows what each node reports
//// (node-agent's session for the VM, or the guest's own `STATUS` when
//// that session is gone), and handles what a node can't do for itself:
////
////   - a node that went away mid-upgrade (halted, VM stopped) - wait for
////     the VM to stop and restart it on its recorded release, which is
////     still the old one (the upgrade was never made permanent);
////   - a node whose in-place rollback failed (`needs_restart`) - the same;
////   - a restart that fails too - `rollback_failed`, and the cold-redeploy
////     fallback, which raises the alert;
////   - one node failing in a multi-node rollout - stop there, and roll the
////     nodes this rollout already committed back (`DOWNGRADE`).

import control_plane/deploy/node_agent_client.{type Client}
import control_plane/persistence/hot_deploys.{type HotDeploy}
import control_plane/persistence/hot_upgrade_attempts.{
  type Attempt, type AttemptStatus,
}
import control_plane/persistence/hot_upgrade_events
import control_plane/persistence/ids.{type ReleaseId}
import control_plane/persistence/instances
import control_plane/persistence/nodes
import control_plane/persistence/placements
import gleam/erlang/process
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import pog

pub type RolloutDeps {
  RolloutDeps(
    db: pog.Connection,
    node_agent_client: fn(nodes.Node) -> Client,
    /// Boots a stopped or failed instance again on its recorded release
    /// (`deploy.restart_instance`, with the instance's resources).
    restart_instance: fn(instances.Instance) -> Result(Nil, String),
    /// The last resort when a node can't be brought back on its old
    /// release: a cold redeploy of it, and the alert that goes with it.
    on_needs_cold_redeploy: fn(instances.Instance, String) -> Nil,
    poll_interval_ms: Int,
    /// How long to follow one attempt before leaving it for a later
    /// `continue` (a node-agent that stopped answering).
    attempt_timeout_ms: Int,
    /// How long to wait for a VM to stop after its node went away.
    vm_stop_timeout_ms: Int,
  )
}

pub type RolloutOutcome {
  RolloutOutcome(
    deploy: HotDeploy,
    attempts: List(Attempt),
    placement_advanced: Bool,
  )
}

/// Starts, or resumes, `deploy`: settles any attempt that is still in
/// flight, then either rolls the rest of the placement forward or - once
/// any node has failed - halts and reverts the nodes this rollout already
/// committed. Leaves the deploy active (for a later call) only when a node
/// couldn't be reached to find out how its attempt ended.
pub fn continue(
  deps: RolloutDeps,
  deploy: HotDeploy,
) -> Result(RolloutOutcome, String) {
  use placement <- result.try(
    placements.get_by_id(deps.db, deploy.placement_id)
    |> result.map_error(string.inspect),
  )
  use attempts <- result.try(
    hot_upgrade_attempts.list_for_deploy(deps.db, deploy.id)
    |> result.map_error(string.inspect),
  )

  // 1. Whatever was in flight when this rollout was last looked at.
  let settled =
    list.map(attempts, fn(attempt) {
      case hot_upgrade_attempts.is_active(attempt.status) {
        False -> Ok(attempt.status)
        True -> settle(deps, deploy, attempt)
      }
    })
  case list.any(settled, result.is_error) {
    True -> finish(deps, deploy, placement, False)
    False -> {
      let failed =
        list.find(list.zip(attempts, settled), fn(pair) {
          pair.1 != Ok(hot_upgrade_attempts.Permanent)
        })
      case failed, deploy.status {
        Ok(#(attempt, _)), _ -> halt(deps, deploy, placement, attempt)
        Error(Nil), hot_upgrade_attempts.RollingBack ->
          halt_with(deps, deploy, placement, option.unwrap(deploy.reason, ""))
        Error(Nil), _ -> roll_forward(deps, deploy, placement)
      }
    }
  }
}

// ------------------------------------------------------------ rolling forward

fn roll_forward(
  deps: RolloutDeps,
  deploy: HotDeploy,
  placement: placements.Placement,
) -> Result(RolloutOutcome, String) {
  use remaining <- result.try(remaining_instances(deps, deploy))
  case remaining {
    [] -> commit(deps, deploy, placement)
    [instance, ..] -> {
      let _ = set_deploy(deps, deploy, hot_upgrade_attempts.Upgrading, "")
      use attempt <- result.try(
        hot_upgrade_attempts.create_for_deploy(
          deps.db,
          instance.id,
          deploy.from_release_id,
          deploy.to_release_id,
          deploy.id,
        )
        |> result.map_error(string.inspect),
      )
      case upgrade_instance(deps, deploy, attempt, instance) {
        // Couldn't tell how it ended: leave it for a later `continue`.
        Error(Nil) -> finish(deps, deploy, placement, False)
        Ok(hot_upgrade_attempts.Permanent) ->
          roll_forward(deps, deploy, placement)
        Ok(_) -> halt(deps, deploy, placement, attempt)
      }
    }
  }
}

/// Running instances of the placement still on the release being
/// replaced, that this rollout hasn't tried yet.
fn remaining_instances(
  deps: RolloutDeps,
  deploy: HotDeploy,
) -> Result(List(instances.Instance), String) {
  use all <- result.try(
    instances.list_for_placement(deps.db, deploy.placement_id)
    |> result.map_error(string.inspect),
  )
  use attempts <- result.try(
    hot_upgrade_attempts.list_for_deploy(deps.db, deploy.id)
    |> result.map_error(string.inspect),
  )
  let tried = list.map(attempts, fn(a) { a.instance_id })
  Ok(
    list.filter(all, fn(instance) {
      instance.status == instances.Running
      && instance.release_id == deploy.from_release_id
      && !list.contains(tried, instance.id)
    }),
  )
}

fn commit(
  deps: RolloutDeps,
  deploy: HotDeploy,
  placement: placements.Placement,
) -> Result(RolloutOutcome, String) {
  let _ = set_deploy(deps, deploy, hot_upgrade_attempts.Permanent, "")
  use advanced <- result.try(advance_placement(
    deps.db,
    placement,
    deploy.from_release_id,
    deploy.to_release_id,
  ))
  finish(deps, deploy, placement, advanced)
}

/// Moves the placement to `new_release_id` once none of its running
/// instances is left on `old_release_id` - so a restart or scale-up
/// (which start instances at the placement's desired release) never
/// boots code older than what the instances were upgraded to.
pub fn advance_placement(
  db: pog.Connection,
  placement: placements.Placement,
  old_release_id: ReleaseId,
  new_release_id: ReleaseId,
) -> Result(Bool, String) {
  use all <- result.try(
    instances.list_for_placement(db, placement.id)
    |> result.map_error(string.inspect),
  )
  let still_old =
    list.any(all, fn(instance) {
      instance.status == instances.Running
      && instance.release_id == old_release_id
    })
  case still_old {
    True -> Ok(False)
    False ->
      placements.upsert(
        db,
        placement.app_id,
        placement.region_id,
        new_release_id,
        placement.desired_replica_count,
      )
      |> result.map(fn(_) { True })
      |> result.map_error(string.inspect)
  }
}

// ------------------------------------------------------------------- halting

fn halt(
  deps: RolloutDeps,
  deploy: HotDeploy,
  placement: placements.Placement,
  failed: Attempt,
) -> Result(RolloutOutcome, String) {
  use latest <- result.try(
    hot_upgrade_attempts.list_for_deploy(deps.db, deploy.id)
    |> result.map(list.find(_, fn(a) { a.id == failed.id }))
    |> result.map_error(string.inspect),
  )
  let reason = case latest {
    Ok(a) ->
      "instance "
      <> ids.instance_id_to_string(a.instance_id)
      <> ": "
      <> option.unwrap(a.detail, "failed")
    Error(Nil) -> "an instance failed"
  }
  halt_with(deps, deploy, placement, reason)
}

/// Stops the rollout and rolls back every instance it already committed.
fn halt_with(
  deps: RolloutDeps,
  deploy: HotDeploy,
  placement: placements.Placement,
  reason: String,
) -> Result(RolloutOutcome, String) {
  let _ = set_deploy(deps, deploy, hot_upgrade_attempts.RollingBack, reason)
  use attempts <- result.try(
    hot_upgrade_attempts.list_for_deploy(deps.db, deploy.id)
    |> result.map_error(string.inspect),
  )
  let reverted =
    attempts
    |> list.filter(fn(a) { a.status == hot_upgrade_attempts.Permanent })
    |> list.map(fn(attempt) { revert_instance(deps, deploy, attempt, reason) })
  let all_attempts =
    hot_upgrade_attempts.list_for_deploy(deps.db, deploy.id)
    |> result.unwrap(attempts)
  let failed_to_revert =
    list.any(reverted, fn(r) { r != Ok(hot_upgrade_attempts.RolledBack) })
    || list.any(all_attempts, fn(a) {
      a.status == hot_upgrade_attempts.RollbackFailed
    })
  let final = case failed_to_revert {
    True -> hot_upgrade_attempts.RollbackFailed
    False -> hot_upgrade_attempts.RolledBack
  }
  let _ = set_deploy(deps, deploy, final, reason)
  finish(deps, deploy, placement, False)
}

/// Rolls one instance this rollout had committed back to the old release.
fn revert_instance(
  deps: RolloutDeps,
  deploy: HotDeploy,
  attempt: Attempt,
  reason: String,
) -> Result(AttemptStatus, Nil) {
  use #(instance, client, vm_id) <- result.try(target(deps, attempt))
  set_attempt(deps, attempt, hot_upgrade_attempts.RollingBack, reason)
  let started =
    node_agent_client.start_hot_downgrade(
      client,
      vm_id,
      deploy.release_app,
      deploy.to_vsn,
      deploy.from_vsn,
    )
  let outcome = case started {
    Ok(node_agent_client.InProgress) | Error(node_agent_client.AlreadyExists) ->
      follow(deps, attempt, client, vm_id, 0) |> result.map(fn(p) { p.status })
    Ok(status) -> Ok(status)
    Error(err) -> Ok(node_agent_client.UpgradeFailed(string.inspect(err)))
  }
  case outcome {
    Ok(node_agent_client.Permanent) -> {
      let _ =
        instances.update_release(deps.db, instance.id, deploy.from_release_id)
      set_attempt(
        deps,
        attempt,
        hot_upgrade_attempts.RolledBack,
        "rollout halted, reverted: " <> reason,
      )
      Ok(hot_upgrade_attempts.RolledBack)
    }
    Ok(other) -> {
      let why = "could not revert after the rollout halted: " <> describe(other)
      set_attempt(deps, attempt, hot_upgrade_attempts.RollbackFailed, why)
      deps.on_needs_cold_redeploy(instance, why)
      Ok(hot_upgrade_attempts.RollbackFailed)
    }
    Error(Nil) -> Error(Nil)
  }
}

// ------------------------------------------------------- one instance's attempt

/// Hands the package to one instance and follows it to an outcome.
fn upgrade_instance(
  deps: RolloutDeps,
  deploy: HotDeploy,
  attempt: Attempt,
  instance: instances.Instance,
) -> Result(AttemptStatus, Nil) {
  use #(_, client, vm_id) <- result.try(target(deps, attempt))
  set_attempt(deps, attempt, hot_upgrade_attempts.Upgrading, "")
  let started =
    node_agent_client.start_hot_upgrade(
      client,
      vm_id,
      node_agent_client.HotUpgradeRequest(
        release_name: deploy.release_app,
        current_vsn: deploy.from_vsn,
        new_vsn: deploy.to_vsn,
        package_source: deploy.package_source,
        package_sha256: deploy.package_sha256,
      ),
    )
  case started {
    Ok(node_agent_client.InProgress) | Error(node_agent_client.AlreadyExists) ->
      settle_following(deps, deploy, attempt, instance, client, vm_id, 0)
    Ok(status) ->
      Ok(resolve(deps, deploy, attempt, instance, status, deploy.to_vsn))
    Error(err) ->
      Ok(resolve(
        deps,
        deploy,
        attempt,
        instance,
        node_agent_client.UpgradeFailed(string.inspect(err)),
        deploy.to_vsn,
      ))
  }
}

/// Finds out how an attempt that was in flight ended.
fn settle(
  deps: RolloutDeps,
  deploy: HotDeploy,
  attempt: Attempt,
) -> Result(AttemptStatus, Nil) {
  use #(instance, client, vm_id) <- result.try(target(deps, attempt))
  settle_following(
    deps,
    deploy,
    attempt,
    instance,
    client,
    vm_id,
    stored_events(deps, attempt),
  )
}

fn settle_following(
  deps: RolloutDeps,
  deploy: HotDeploy,
  attempt: Attempt,
  instance: instances.Instance,
  client: Client,
  vm_id: String,
  already_seen: Int,
) -> Result(AttemptStatus, Nil) {
  case follow(deps, attempt, client, vm_id, already_seen) {
    Ok(progress) ->
      Ok(resolve(
        deps,
        deploy,
        attempt,
        instance,
        progress.status,
        progress.target_vsn,
      ))
    Error(Nil) -> from_guest(deps, deploy, attempt, instance, client, vm_id)
  }
}

/// Polls node-agent's session until it has an outcome, recording each
/// new event (after the session's first `already_seen`, which are stored
/// already) and the phase it signals. `Error(Nil)`: node-agent has no
/// session (it restarted) or stopped answering before the timeout.
fn follow(
  deps: RolloutDeps,
  attempt: Attempt,
  client: Client,
  vm_id: String,
  already_seen: Int,
) -> Result(node_agent_client.UpgradeProgress, Nil) {
  let base = stored_events(deps, attempt) - already_seen
  follow_loop(
    deps,
    attempt,
    client,
    vm_id,
    base,
    already_seen,
    deps.attempt_timeout_ms,
  )
}

fn follow_loop(
  deps: RolloutDeps,
  attempt: Attempt,
  client: Client,
  vm_id: String,
  base: Int,
  seen: Int,
  budget_ms: Int,
) -> Result(node_agent_client.UpgradeProgress, Nil) {
  case node_agent_client.upgrade_progress(client, vm_id) {
    Error(node_agent_client.NotFound) -> Error(Nil)
    Error(_) if budget_ms <= 0 -> Error(Nil)
    Error(_) -> {
      process.sleep(deps.poll_interval_ms)
      follow_loop(
        deps,
        attempt,
        client,
        vm_id,
        base,
        seen,
        budget_ms - deps.poll_interval_ms,
      )
    }
    Ok(progress) -> {
      let new = list.drop(progress.events, seen)
      record_events(deps, attempt, base + seen, new)
      let seen = seen + list.length(new)
      case progress.status {
        node_agent_client.InProgress if budget_ms <= 0 -> Error(Nil)
        node_agent_client.InProgress -> {
          process.sleep(deps.poll_interval_ms)
          follow_loop(
            deps,
            attempt,
            client,
            vm_id,
            base,
            seen,
            budget_ms - deps.poll_interval_ms,
          )
        }
        _ -> Ok(progress)
      }
    }
  }
}

/// Stores events from sequence number `seen + 1` on, moving the attempt
/// (and its rollout) to the phase an event signals.
fn record_events(
  deps: RolloutDeps,
  attempt: Attempt,
  seen: Int,
  events: List(String),
) -> Nil {
  list.index_map(events, fn(line, i) {
    let #(phase, detail) = hot_upgrade_events.parse_line(line)
    let _ =
      hot_upgrade_events.append(
        deps.db,
        attempt.id,
        seen + i + 1,
        phase,
        detail,
      )
    case phase_status(phase) {
      Some(status) -> set_attempt(deps, attempt, status, "")
      None -> Nil
    }
  })
  Nil
}

fn phase_status(phase: String) -> option.Option(AttemptStatus) {
  case phase {
    "soaking" -> Some(hot_upgrade_attempts.Soaking)
    "rollback_started"
    | "install_failed_node_restarting"
    | "downgrade_started" -> Some(hot_upgrade_attempts.RollingBack)
    _ -> None
  }
}

fn stored_events(deps: RolloutDeps, attempt: Attempt) -> Int {
  hot_upgrade_events.list_for_attempt(deps.db, attempt.id)
  |> result.map(list.length)
  |> result.unwrap(0)
}

/// Records how an attempt ended; handles the endings a node can't
/// recover from on its own.
fn resolve(
  deps: RolloutDeps,
  deploy: HotDeploy,
  attempt: Attempt,
  instance: instances.Instance,
  status: node_agent_client.UpgradeStatus,
  target_vsn: String,
) -> AttemptStatus {
  case status {
    // A downgrade session (the rollout halted and this instance was being
    // reverted when it was last looked at) made the *old* release
    // permanent again.
    node_agent_client.Permanent if target_vsn == deploy.from_vsn -> {
      let _ =
        instances.update_release(deps.db, instance.id, deploy.from_release_id)
      set_attempt(
        deps,
        attempt,
        hot_upgrade_attempts.RolledBack,
        "rollout halted, reverted",
      )
      hot_upgrade_attempts.RolledBack
    }
    node_agent_client.Permanent -> {
      let _ =
        instances.update_release(deps.db, instance.id, deploy.to_release_id)
      set_attempt(deps, attempt, hot_upgrade_attempts.Permanent, "")
      hot_upgrade_attempts.Permanent
    }
    node_agent_client.RolledBack(reason) -> {
      set_attempt(deps, attempt, hot_upgrade_attempts.RolledBack, reason)
      hot_upgrade_attempts.RolledBack
    }
    node_agent_client.UpgradeFailed(reason) ->
      case string.contains(reason, "needs_restart") {
        True ->
          recover_by_restart(
            deps,
            attempt,
            instance,
            "in-place rollback failed: " <> reason,
          )
        False -> {
          set_attempt(deps, attempt, hot_upgrade_attempts.Failed, reason)
          hot_upgrade_attempts.Failed
        }
      }
    node_agent_client.Lost(reason) ->
      recover_lost(
        deps,
        deploy,
        attempt,
        instance,
        reason,
        deps.vm_stop_timeout_ms,
      )
    node_agent_client.InProgress -> attempt.status
  }
}

/// The connection to the guest dropped before a verdict. That's either a
/// node that went away (halted, VM stopped) - restart it - or one that
/// OTP restarted in place after a failed install, which comes back up on
/// its own, on the old release. So ask the guest first, and only restart
/// a VM that has actually stopped. (Found on a real VM: a crash in
/// `code_change` restarted the node in place faster than the guest agent
/// could send its verdict.)
fn recover_lost(
  deps: RolloutDeps,
  deploy: HotDeploy,
  attempt: Attempt,
  instance: instances.Instance,
  reason: String,
  budget_ms: Int,
) -> AttemptStatus {
  let went_away = "node went away mid-upgrade (" <> reason <> ")"
  case target_for(deps, instance) {
    Error(Nil) -> recover_by_restart(deps, attempt, instance, went_away)
    Ok(#(_, client, vm_id)) ->
      case node_agent_client.release_status(client, vm_id) {
        Ok(status) if !status.busy ->
          resolve(
            deps,
            deploy,
            attempt,
            instance,
            guest_outcome(deploy, status),
            deploy.to_vsn,
          )
        _ ->
          case node_agent_client.get_vm_status(client, vm_id) {
            Ok(node_agent_client.Stopped)
            | Ok(node_agent_client.Crashed(_))
            | Error(node_agent_client.NotFound) ->
              recover_by_restart(deps, attempt, instance, went_away)
            _ if budget_ms <= 0 ->
              recover_by_restart(deps, attempt, instance, went_away)
            _ -> {
              process.sleep(deps.poll_interval_ms)
              recover_lost(
                deps,
                deploy,
                attempt,
                instance,
                reason,
                budget_ms - deps.poll_interval_ms,
              )
            }
          }
      }
  }
}

/// The node is gone (or stopping itself): once its VM has stopped,
/// restart it on its recorded release - still the old one, the upgrade
/// never became permanent - and fall back to a cold redeploy if that
/// fails.
fn recover_by_restart(
  deps: RolloutDeps,
  attempt: Attempt,
  instance: instances.Instance,
  reason: String,
) -> AttemptStatus {
  set_attempt(deps, attempt, hot_upgrade_attempts.RollingBack, reason)
  let _ = wait_for_vm_stop(deps, instance, deps.vm_stop_timeout_ms)
  let _ = instances.update_status(deps.db, instance.id, instances.Failed)
  case deps.restart_instance(instance) {
    Ok(Nil) -> {
      set_attempt(
        deps,
        attempt,
        hot_upgrade_attempts.RolledBack,
        reason <> "; restarted on the previous release",
      )
      hot_upgrade_attempts.RolledBack
    }
    Error(why) -> {
      let full = reason <> "; restart failed: " <> why
      set_attempt(deps, attempt, hot_upgrade_attempts.RollbackFailed, full)
      deps.on_needs_cold_redeploy(instance, full)
      hot_upgrade_attempts.RollbackFailed
    }
  }
}

fn wait_for_vm_stop(
  deps: RolloutDeps,
  instance: instances.Instance,
  budget_ms: Int,
) -> Result(Nil, Nil) {
  use #(_, client, vm_id) <- result.try(target_for(deps, instance))
  case node_agent_client.get_vm_status(client, vm_id) {
    Ok(node_agent_client.Stopped)
    | Ok(node_agent_client.Crashed(_))
    | Error(node_agent_client.NotFound) -> Ok(Nil)
    _ if budget_ms <= 0 -> Error(Nil)
    _ -> {
      process.sleep(deps.poll_interval_ms)
      wait_for_vm_stop(deps, instance, budget_ms - deps.poll_interval_ms)
    }
  }
}

/// node-agent has no session for this VM any more (it restarted): ask
/// the guest agent itself how its last upgrade ended.
fn from_guest(
  deps: RolloutDeps,
  deploy: HotDeploy,
  attempt: Attempt,
  instance: instances.Instance,
  client: Client,
  vm_id: String,
) -> Result(AttemptStatus, Nil) {
  case node_agent_client.release_status(client, vm_id) {
    Error(_) -> {
      // The guest doesn't answer either: if its VM is down, restart it.
      case node_agent_client.get_vm_status(client, vm_id) {
        Ok(node_agent_client.Stopped)
        | Ok(node_agent_client.Crashed(_))
        | Error(node_agent_client.NotFound) ->
          Ok(recover_by_restart(
            deps,
            attempt,
            instance,
            "node went away mid-upgrade",
          ))
        _ -> Error(Nil)
      }
    }
    Ok(status) if status.busy -> {
      process.sleep(deps.poll_interval_ms)
      from_guest(deps, deploy, attempt, instance, client, vm_id)
    }
    Ok(status) ->
      Ok(resolve(
        deps,
        deploy,
        attempt,
        instance,
        guest_outcome(deploy, status),
        deploy.to_vsn,
      ))
  }
}

fn guest_outcome(
  deploy: HotDeploy,
  status: node_agent_client.ReleaseStatus,
) -> node_agent_client.UpgradeStatus {
  let last_outcome = case string.split_once(status.last, ":") {
    Ok(#(vsn, outcome)) if vsn == deploy.to_vsn -> outcome
    _ -> "none"
  }
  case status.permanent == deploy.to_vsn, last_outcome {
    True, _ -> node_agent_client.Permanent
    False, _ if status.last == deploy.from_vsn <> ":permanent" ->
      node_agent_client.RolledBack("reverted after the rollout halted")
    False, "rolled_back" ->
      node_agent_client.RolledBack("reported by the guest after the fact")
    False, "in_progress" ->
      // It never finished: the node restarted mid-upgrade, and came back
      // on its permanent release.
      node_agent_client.RolledBack(
        "the node restarted mid-upgrade, on " <> status.permanent,
      )
    False, _ ->
      node_agent_client.UpgradeFailed(
        "the guest reports "
        <> status.last
        <> ", permanent "
        <> status.permanent,
      )
  }
}

// ------------------------------------------------------------------- helpers

fn target(
  deps: RolloutDeps,
  attempt: Attempt,
) -> Result(#(instances.Instance, Client, String), Nil) {
  use instance <- result.try(
    instances.get_by_id(deps.db, attempt.instance_id)
    |> result.replace_error(Nil),
  )
  target_for(deps, instance)
}

fn target_for(
  deps: RolloutDeps,
  instance: instances.Instance,
) -> Result(#(instances.Instance, Client, String), Nil) {
  use node <- result.try(
    nodes.get_by_id(deps.db, instance.node_id) |> result.replace_error(Nil),
  )
  Ok(#(
    instance,
    deps.node_agent_client(node),
    ids.instance_id_to_string(instance.id),
  ))
}

fn set_attempt(
  deps: RolloutDeps,
  attempt: Attempt,
  status: AttemptStatus,
  detail: String,
) -> Nil {
  let detail = case detail {
    "" -> None
    d -> Some(d)
  }
  let _ =
    hot_upgrade_attempts.update_status(deps.db, attempt.id, status, detail)
  Nil
}

fn set_deploy(
  deps: RolloutDeps,
  deploy: HotDeploy,
  status: AttemptStatus,
  reason: String,
) -> Result(HotDeploy, Nil) {
  hot_deploys.update_status(deps.db, deploy.id, status, reason)
  |> result.replace_error(Nil)
}

fn finish(
  deps: RolloutDeps,
  deploy: HotDeploy,
  _placement: placements.Placement,
  advanced: Bool,
) -> Result(RolloutOutcome, String) {
  use latest <- result.try(
    hot_deploys.get(deps.db, deploy.id) |> result.map_error(string.inspect),
  )
  use attempts <- result.try(
    hot_upgrade_attempts.list_for_deploy(deps.db, deploy.id)
    |> result.map_error(string.inspect),
  )
  Ok(RolloutOutcome(latest, attempts, advanced))
}

fn describe(status: node_agent_client.UpgradeStatus) -> String {
  case status {
    node_agent_client.InProgress -> "still in progress"
    node_agent_client.Permanent -> "permanent"
    node_agent_client.RolledBack(r) -> "rolled back: " <> r
    node_agent_client.UpgradeFailed(r) -> "failed: " <> r
    node_agent_client.Lost(r) -> "lost: " <> r
  }
}
