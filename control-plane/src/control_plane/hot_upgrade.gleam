//// Orchestrates a hot-upgrade deploy: reuses `hotupgrade.gleam`'s
//// diffing/relup output, packages it for shipment, and drives every
//// currently-`Running` instance of an app/region through node-agent's
//// new `POST /vms/:id/hot-upgrade` endpoint - the "push code into an
//// already-running node" sibling `control_plane/deploy.gleam`'s own
//// doc comment already named. A separate module rather than a new
//// branch inside `deploy_cold`: a hot upgrade targets *existing*
//// instances (no scheduler placement, no new rootfs image, no
//// cutover/draining), different enough in shape that force-fitting it
//// into that pipeline would cost more clarity than it saves. Mirrors
//// its `Deps`-injection shape instead, for the same testability
//// reasons.
////
//// **What actually drives the hot-swap, guest-side** is
//// `priv/guest_agent/gooey_upgrade_agent.erl` - a small, dependency-
//// free Erlang module (`stage_guest_agent`, below) that this pipeline
//// compiles and stages into *every* release's own shipment - cold
//// deploys included, via `deploy.gleam`'s own call into this module -
//// so a release is always hot-upgrade-ready by the time anyone tries,
//// not just the ones that happen to go through this path. It runs
//// *inside* the same BEAM node as the tenant release itself (not a
//// separate process - `release_handler` only ever operates on its own
//// node's own code) and is reachable only from node-agent, never
//// control-plane directly - see `deploy/node_agent_client.gleam`'s own
//// doc comment on why (node-agent shares a host, and therefore a local
//// point-to-point link, with every VM it starts; control-plane does
//// not). See that `.erl` file's own doc comment for the wire protocol
//// and the exact `release_handler` sequence it runs, and
//// `docs/hot-upgrade-deploy.md` for the full design writeup, including
//// what this task could and couldn't verify without a real
//// `/dev/kvm`.
////
//// **The false-negatives-cheap/false-positives-expensive bias
//// continues past `hotupgrade.gleam`'s own boundary**: any instance
//// this module can't confirm reached `Permanent` is left exactly as
//// `hot_upgrade_attempts` recorded it (`Failed`, or stuck at
//// `Pending`/`Installed` if control-plane itself died mid-attempt) -
//// nothing here retries automatically or guesses that "probably
//// fine." A caller (a human operator today; per the task brief,
//// automatic retry/rollback is explicitly a separate, still-Backlog
//// task) decides what to do next, informed by that exact state.

import control_plane/build/artifact_storage.{type StorageConfig}
import control_plane/build/shell
import control_plane/build/tar_ffi
import control_plane/deploy/node_agent_client.{type Client}
import control_plane/deploy/rootfs_builder.{type Build}
import control_plane/deploy/rootfs_image
import control_plane/hot_rollout
import control_plane/hotupgrade
import control_plane/hotupgrade/module_diff
import control_plane/persistence/hot_deploys
import control_plane/persistence/ids.{
  type ApplicationId, type RegionId, type ReleaseId,
}
import control_plane/persistence/instances
import control_plane/persistence/nodes
import control_plane/persistence/placements
import control_plane/persistence/releases
import filepath
import gleam/bit_array
import gleam/crypto
import gleam/float
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import pog
import simplifile
import youid/uuid

pub type Deps {
  Deps(
    db: pog.Connection,
    storage: StorageConfig,
    /// Builds the client used to reach a chosen node's node-agent - see
    /// `deploy.mesh_ip_node_agent_client`'s own doc comment; this
    /// module takes the same shape as its own `Deps` field for the
    /// same reason (a test's "node" is an unreachable fixture row).
    node_agent_client: fn(nodes.Node) -> Client,
    /// Turns a just-uploaded hot-upgrade package's storage key into
    /// the URL node-agent fetches it from - `default_package_url`
    /// (this module's own production default) mirrors
    /// `deploy.default_rootfs_image_url` exactly (same storage,
    /// same path-style construction); kept as its own small function
    /// here rather than importing that one to avoid a
    /// `deploy.gleam` <-> `hot_upgrade.gleam` import cycle (`deploy.gleam`
    /// itself calls into this module's `stage_guest_agent`).
    package_url: fn(StorageConfig, String) -> String,
    /// Path to `priv/guest_agent/gooey_upgrade_agent.erl`'s source -
    /// injectable (rather than a hardcoded relative path) so a test
    /// running from a different working directory can still find it.
    guest_agent_source: String,
    /// Health-gate tunables packaged with every hot upgrade - see
    /// `GateConfig`.
    gate_config: GateConfig,
    /// Called when an attempt ends with the node in a state hot upgrade
    /// can't recover (the guest agent reports `needs_cold_redeploy`:
    /// e.g. the rollback itself failed). The caller owns the fallback -
    /// a cold redeploy needs app/region/resource context this module
    /// doesn't have - and the alert. Receives the instance and reason.
    on_needs_cold_redeploy: fn(instances.Instance, String) -> Nil,
    /// Boots a stopped or failed instance again on its recorded release -
    /// `deploy.restart_instance` with the instance's resources. How a node
    /// that went away mid-upgrade comes back on the old release.
    restart_instance: fn(instances.Instance) -> Result(Nil, String),
    /// After a rollout of a placement rolls back, another one isn't
    /// started for this long.
    rollback_cooldown_seconds: Int,
    /// How often a rollout polls node-agent for an attempt's progress,
    /// how long it follows one attempt before leaving it for `resume`,
    /// and how long it waits for a VM to stop after its node went away.
    poll_interval_ms: Int,
    attempt_timeout_ms: Int,
    vm_stop_timeout_ms: Int,
    /// Builds the rootfs image of the release being upgraded *to*, and
    /// where node-agent fetches it from - the same two injectable pieces
    /// as `deploy.Deps`'s `build_rootfs`/`rootfs_image_url`. See
    /// `deploy_hot` for why a hot deploy needs an image at all.
    build_rootfs: Build,
    rootfs_image_url: fn(StorageConfig, String) -> String,
  )
}

pub fn default_package_url(storage: StorageConfig, key: String) -> String {
  storage.endpoint <> "/" <> storage.bucket <> "/" <> key
}

pub type StageError {
  StageDirFailed(reason: String)
  CompileFailed(reason: String)
  EntrypointNotFound(reason: String)
  EntrypointMissingEvalLine
  EntrypointWriteFailed(reason: String)
}

/// Compiles the guest agent and stages it into `release_dir` (a
/// `gleam export erlang-shipment` output directory) at
/// `gooey_agent/ebin/` - a plain top-level `<app>/ebin`-shaped
/// directory, so entrypoint.sh's own `-pa "$BASE"/*/ebin` glob picks it
/// up with **no path changes needed at all**. The one edit this makes
/// to `entrypoint.sh` itself: prepending `gooey_upgrade_agent:start(), `
/// and `gooey_observe_agent:start(), ` to its `-eval` argument, so the agent starts (and returns
/// immediately - see that module's own `start/0`) before
/// `$PACKAGE@@main:run($PACKAGE)` takes over the same `-eval`
/// expression. Idempotent: safe to call again on a `release_dir`
/// that's already staged (`deploy.gleam` calls this for every deploy,
/// cold or hot).
pub fn stage_guest_agent(
  release_dir: String,
  guest_agent_source: String,
) -> Result(Nil, StageError) {
  let ebin_dir = release_dir <> "/gooey_agent/ebin"
  use Nil <- result.try(
    simplifile.create_directory_all(ebin_dir)
    |> result.map_error(fn(err) {
      StageDirFailed(simplifile.describe_error(err))
    }),
  )
  use Nil <- result.try(compile_guest_agent(ebin_dir, guest_agent_source))
  patch_entrypoint(release_dir)
}

/// Compiles *every* `.erl` file next to `source` (the guest agent is
/// `gooey_upgrade_agent.erl` plus `gooey_upgrade_gate.erl`, the
/// connection-draining gate it drives) - `source` names the agent file
/// only so `Deps.guest_agent_source` keeps its one-path shape.
fn compile_guest_agent(
  ebin_dir: String,
  source: String,
) -> Result(Nil, StageError) {
  let dir = filepath.directory_name(source)
  use entries <- result.try(
    simplifile.read_directory(dir)
    |> result.map_error(fn(err) {
      CompileFailed(
        "could not list " <> dir <> ": " <> simplifile.describe_error(err),
      )
    }),
  )
  let sources =
    entries
    |> list.filter(fn(entry) { string.ends_with(entry, ".erl") })
    |> list.map(fn(entry) { filepath.join(dir, entry) })
  case
    shell.run(
      command: "erlc",
      args: list.append(["-o", ebin_dir], sources),
      cwd: None,
      env: [],
      timeout_ms: Some(30_000),
    )
  {
    Ok(shell.CommandResult(0, _output)) -> Ok(Nil)
    Ok(shell.CommandResult(code, output)) ->
      Error(CompileFailed(
        "erlc exited " <> string.inspect(code) <> ": " <> output,
      ))
    Error(shell.ExecutableNotFound(cmd)) ->
      Error(CompileFailed("executable not found: " <> cmd))
    Error(shell.TimedOut(_)) -> Error(CompileFailed("erlc timed out"))
  }
}

const eval_needle = "-eval \""

const agent_start_prefix = "gooey_upgrade_agent:start(), "

/// Starts the observe sampler (`priv/guest_agent/gooey_observe_agent.erl`,
/// docs/node-observability.md) right after the upgrade agent. Its `start/0`
/// never raises and returns at once, so a failure to observe cannot stop
/// the release from booting.
const observe_start_prefix = "gooey_observe_agent:start(), "

fn patch_entrypoint(release_dir: String) -> Result(Nil, StageError) {
  let path = release_dir <> "/entrypoint.sh"
  use content <- result.try(
    simplifile.read(path)
    |> result.map_error(fn(err) {
      EntrypointNotFound(simplifile.describe_error(err))
    }),
  )
  // Two independent, idempotent steps: an entrypoint staged before the
  // observe agent existed has the first prefix and gets only the second.
  use with_upgrade <- result.try(
    case string.contains(content, agent_start_prefix) {
      True -> Ok(content)
      False ->
        case string.contains(content, eval_needle) {
          False -> Error(EntrypointMissingEvalLine)
          True ->
            Ok(string.replace(
              content,
              eval_needle,
              eval_needle <> agent_start_prefix,
            ))
        }
    },
  )
  let patched = case string.contains(with_upgrade, observe_start_prefix) {
    True -> with_upgrade
    False ->
      string.replace(
        with_upgrade,
        agent_start_prefix,
        agent_start_prefix <> observe_start_prefix,
      )
  }
  case patched == content {
    True -> Ok(Nil)
    False ->
      simplifile.write(path, patched)
      |> result.map_error(fn(err) {
        EntrypointWriteFailed(simplifile.describe_error(err))
      })
  }
}

pub type PackageError {
  PackageStageFailed(reason: String)
  PackageMissingRelup
  PackageCreateFailed(reason: String)
}

/// Tunables for the post-upgrade health gate (see
/// `priv/guest_agent/gooey_upgrade_gate.erl`, which reads these from a
/// `gate.config` term file packaged alongside the release).
/// `connections`/`health` are `#(Module, Function)` pairs an *app*
/// exports: `connections` returns the app's long-lived connection
/// processes (`[pid]`, or `[#(Type, [pid])]`), `health` returns `ok` or
/// `{error, Reason}`. Both optional - without `connections` the gate
/// still watches the release app, supervisor restarts and `health`.
///
/// The soak window (`window_ms`) is also what automatic rollback watches
/// (see docs/hot-upgrade-deploy.md, "Automatic rollback"): the new
/// release stays un-permanent until it passes, and any of these fails it
/// - the release app stopping, a crash loop (`max_restarts` supervisor
/// child restarts within `restart_window_ms`, or any supervisor giving
/// up), `health_failures` consecutive failed or timed-out
/// (`health_timeout_ms`) health probes, connection processes dying or
/// disappearing (`max_abnormal_exits`, `max_lost_ratio`), and - only if
/// set to 0 or more - error-level log events (`max_error_reports`; `-1`
/// disables it, the default, since a single crash report is too noisy a
/// signal on its own). Restarts and failed probes during the first
/// `grace_ms` don't count: a restart burst while the new code warms up
/// isn't a crash loop.
pub type GateConfig {
  GateConfig(
    window_ms: Int,
    poll_ms: Int,
    suspend_timeout_ms: Int,
    code_change_timeout_ms: Int,
    probe_timeout_ms: Int,
    max_abnormal_exits: Int,
    max_lost_ratio: Float,
    max_error_reports: Int,
    connections: Option(#(String, String)),
    health: Option(#(String, String)),
    grace_ms: Int,
    health_failures: Int,
    health_timeout_ms: Int,
    max_restarts: Int,
    restart_window_ms: Int,
  )
}

/// A 60s soak window with a 2s grace period, no tolerated abnormal exits,
/// up to 5% of connections allowed to close on their own (normal churn),
/// a crash loop at 5 restarts within 10s, and 3 consecutive failed
/// health probes (2s timeout each) to fail.
pub fn default_gate_config() -> GateConfig {
  GateConfig(
    window_ms: 60_000,
    poll_ms: 500,
    suspend_timeout_ms: 5000,
    code_change_timeout_ms: 5000,
    probe_timeout_ms: 1000,
    max_abnormal_exits: 0,
    max_lost_ratio: 0.05,
    max_error_reports: -1,
    connections: None,
    health: None,
    grace_ms: 2000,
    health_failures: 3,
    health_timeout_ms: 2000,
    max_restarts: 5,
    restart_window_ms: 10_000,
  )
}

/// Renders `config` as the Erlang proplist term file the guest reads.
pub fn render_gate_config(config: GateConfig) -> String {
  let mfa = fn(key: String, value: Option(#(String, String))) {
    case value {
      Some(#(m, f)) -> ["{" <> key <> ",{" <> m <> "," <> f <> "}}"]
      None -> []
    }
  }
  let entries =
    list.flatten([
      [
        "{window_ms," <> int.to_string(config.window_ms) <> "}",
        "{poll_ms," <> int.to_string(config.poll_ms) <> "}",
        "{suspend_timeout_ms,"
          <> int.to_string(config.suspend_timeout_ms)
          <> "}",
        "{code_change_timeout_ms,"
          <> int.to_string(config.code_change_timeout_ms)
          <> "}",
        "{probe_timeout_ms," <> int.to_string(config.probe_timeout_ms) <> "}",
        "{max_abnormal_exits,"
          <> int.to_string(config.max_abnormal_exits)
          <> "}",
        "{max_lost_ratio," <> float.to_string(config.max_lost_ratio) <> "}",
        "{max_error_reports,"
          <> case config.max_error_reports < 0 {
          True -> "infinity"
          False -> int.to_string(config.max_error_reports)
        }
          <> "}",
        "{grace_ms," <> int.to_string(config.grace_ms) <> "}",
        "{health_failures," <> int.to_string(config.health_failures) <> "}",
        "{health_timeout_ms," <> int.to_string(config.health_timeout_ms) <> "}",
        "{max_restarts," <> int.to_string(config.max_restarts) <> "}",
        "{restart_window_ms," <> int.to_string(config.restart_window_ms) <> "}",
      ],
      mfa("connections", config.connections),
      mfa("health", config.health),
    ])
  "[" <> string.join(entries, ",\n ") <> "].\n"
}

/// Packages everything the guest agent needs for one hot upgrade into
/// a single gzip tar at `dest_tar_path`: the new `release.rel`,
/// `relup`, and *every* app's full new `ebin/` (not just the changed
/// ones - `hotupgrade.gleam`'s own `work_dir/new` already has all of
/// them, and shipping the unchanged ones too keeps the guest agent's
/// own `set_unpacked/2` AppDirs simple - every app in the new release
/// at one single, uniform, freshly-extracted location - rather than
/// having to mix "new" and "wherever the old shipment already has it"
/// paths for the same call).
pub fn package_upgrade(
  report: hotupgrade.Report,
  work_dir: String,
  release_app: String,
  new_vsn: String,
  gate: GateConfig,
  dest_tar_path: String,
) -> Result(Nil, PackageError) {
  let staging = work_dir <> "/package-staging"
  use Nil <- result.try(
    simplifile.create_directory_all(staging)
    |> result.map_error(fn(err) {
      PackageStageFailed(simplifile.describe_error(err))
    }),
  )

  let rel_path = work_dir <> "/" <> release_app <> "-" <> new_vsn <> ".rel"
  // Named `start.rel`, not `release.rel`: `systools:make_script/2`
  // reads `<RelName>.rel` and writes `<RelName>.{script,boot}` right
  // alongside it, and `release_handler:install_release/2` looks for
  // the boot file at the fixed name `start.boot` (confirmed directly
  // against a real node - see `gooey_upgrade_agent.erl`'s own doc
  // comment) - naming it `start` from the start avoids a rename step.
  use Nil <- result.try(
    simplifile.copy_file(at: rel_path, to: staging <> "/start.rel")
    |> result.map_error(fn(err) {
      PackageStageFailed(simplifile.describe_error(err))
    }),
  )

  use relup_path <- result.try(option.to_result(
    report.relup_path,
    PackageMissingRelup,
  ))
  use Nil <- result.try(
    simplifile.copy_file(at: relup_path, to: staging <> "/relup")
    |> result.map_error(fn(err) {
      PackageStageFailed(simplifile.describe_error(err))
    }),
  )

  let new_work_dir = work_dir <> "/new"
  use Nil <- result.try(
    list.try_each(report.apps, fn(app_report) {
      case app_report.new_vsn {
        None -> Ok(Nil)
        Some(app_vsn) ->
          stage_app(new_work_dir, staging, app_report.app, app_vsn)
      }
    }),
  )

  use Nil <- result.try(
    make_script(staging <> "/start", app_path_dirs(report, staging))
    |> result.map_error(fn(err) { PackageStageFailed(err) }),
  )

  use Nil <- result.try(
    simplifile.write(staging <> "/gate.config", render_gate_config(gate))
    |> result.map_error(fn(err) {
      PackageStageFailed(simplifile.describe_error(err))
    }),
  )

  tar_ffi.create_gzip(staging, dest_tar_path)
  |> result.map_error(PackageCreateFailed)
}

fn app_path_dirs(report: hotupgrade.Report, staging: String) -> List(String) {
  list.filter_map(report.apps, fn(app_report) {
    case app_report.new_vsn {
      Some(vsn) ->
        Ok(staging <> "/apps/" <> app_report.app <> "-" <> vsn <> "/ebin")
      None -> Error(Nil)
    }
  })
}

/// `systools:make_script/2` - see `hot_upgrade_ffi.erl`'s own doc
/// comment on why this needs a small FFI of its own rather than
/// reusing `hotupgrade.gleam`'s: that module's own job stopped at
/// `.appup`/`relup` generation, with no reason to produce a boot
/// script `release_handler:install_release/2` turns out to need.
@external(erlang, "hot_upgrade_ffi", "make_script")
fn make_script(rel_name: String, path_dirs: List(String)) -> Result(Nil, String)

/// Lays each app out at `apps/<app>-<vsn>/ebin` - not the flat
/// `apps/<app>/ebin` a first version of this function used - because
/// the guest agent's own `release_handler:set_unpacked/2` call
/// unconditionally appends `<app>-<vsn>` to whatever directory it's
/// given (confirmed directly against a real node, not assumed - see
/// `gooey_upgrade_agent.erl`'s own doc comment). Naming it this way
/// here means the guest agent needs no per-app workaround for the
/// *new* release the way it does for the currently-running one.
fn stage_app(
  new_work_dir: String,
  staging: String,
  app: String,
  app_vsn: String,
) -> Result(Nil, PackageError) {
  let app_dir = staging <> "/apps/" <> app <> "-" <> app_vsn
  use Nil <- result.try(
    simplifile.create_directory_all(app_dir)
    |> result.map_error(fn(err) {
      PackageStageFailed(simplifile.describe_error(err))
    }),
  )
  simplifile.copy_directory(
    at: new_work_dir <> "/" <> app <> "/ebin",
    to: app_dir <> "/ebin",
  )
  |> result.map_error(fn(err) {
    PackageStageFailed(simplifile.describe_error(err))
  })
}

pub type HotDeployError {
  ReleaseNotFound(reason: String)
  ReleaseNotBuilt(status: releases.ReleaseStatus)
  PlacementNotFound(reason: String)
  ArtifactFetchFailed(reason: String)
  StageGuestAgentFailed(StageError)
  DiffFailed(hotupgrade.DiffError)
  /// The diffing task's own refusal - a real block, not a bug: the
  /// caller should fall back to `deploy.deploy_cold` for this release.
  BlockedByDiff(blocking: List(#(String, String, module_diff.BlockReason)))
  ReleaseAppVersionMissing(app: String)
  PackageFailed(PackageError)
  PackageUploadFailed(reason: String)
  NoRunningInstances
  PersistenceFailed(reason: String)
  /// The upgraded release's rootfs image couldn't be built/recorded -
  /// raised before any instance is touched.
  RootfsImageFailed(rootfs_image.ImageError)
  /// The placement already has a rollout in progress (the deploy lock).
  RolloutInProgress
  /// A rollout of this placement rolled back less than
  /// `Deps.rollback_cooldown_seconds` ago.
  InCooldown
  /// A rollout to this release already rolled back once - never retried
  /// automatically; pass `force: True` to try it again deliberately.
  ReleaseRolledBackBefore
  RolloutFailed(reason: String)
}

/// Runs one hot-upgrade deploy of `new_release_id` for `app_id` in
/// `region_id`, end to end: diff it against whatever release that
/// app+region's placement currently has running, and - only if the
/// diff comes back `Upgradable` - package the result and drive every
/// currently-`Running` instance on the old release through a hot rollout
/// (`hot_rollout.gleam`): one instance at a time, each soaking before it
/// is committed, every step recorded. The first instance that fails -
/// rolled back by its own node, or unable to upgrade at all - halts the
/// rollout, and the instances it already committed are rolled back too.
///
/// Refused while the placement has a rollout in progress, within
/// `Deps.rollback_cooldown_seconds` of one that rolled back, and - unless
/// `force` - for a release a previous rollout already rolled back.
///
/// Two things keep a later restart or scale-up from undoing the upgrade
/// (anything that boots an instance boots its release's rootfs image):
///
///   - Before any instance is touched, the new release's rootfs image is
///     built and recorded (`rootfs_image`) - a hot-upgraded release was
///     otherwise never built as an image at all. If that fails, nothing
///     is upgraded.
///   - Once no running instance is left on the old release, the
///     placement's `desired_release_id` moves to the new one. Until then
///     (some instances rolled back or failed) it stays put, and running
///     `deploy_hot` again retries exactly the instances still on the old
///     release.
pub fn deploy_hot(
  deps: Deps,
  app_id: ApplicationId,
  region_id: RegionId,
  release_app: String,
  new_release_id: ReleaseId,
  force: Bool,
) -> Result(hot_rollout.RolloutOutcome, HotDeployError) {
  use new_release <- result.try(fetch_built_release(deps.db, new_release_id))
  use placement <- result.try(
    placements.get_for_app_region(deps.db, app_id, region_id)
    |> result.map_error(fn(err) { PlacementNotFound(string.inspect(err)) }),
  )
  use Nil <- result.try(may_start(deps, placement, new_release_id, force))
  use old_release <- result.try(fetch_built_release(
    deps.db,
    placement.desired_release_id,
  ))
  use running <- result.try(running_instances_on(
    deps.db,
    placement.id,
    old_release.id,
  ))

  case running {
    [] -> Error(NoRunningInstances)
    _ -> {
      use deploy <- result.try(prepare_rollout(
        deps,
        placement,
        release_app,
        old_release,
        new_release,
      ))
      hot_rollout.continue(rollout_deps(deps), deploy)
      |> result.map_error(RolloutFailed)
    }
  }
}

/// Picks up every rollout a control-plane restart left mid-way (call it
/// once at startup): attempts still in flight are followed to their
/// outcome - from node-agent's session, or the guest's own STATUS - and
/// the rollout then carries on, or halts and reverts, from there.
pub fn resume(
  deps: Deps,
) -> Result(List(Result(hot_rollout.RolloutOutcome, String)), HotDeployError) {
  use active <- result.try(
    hot_deploys.list_active(deps.db)
    |> result.map_error(fn(err) { PersistenceFailed(string.inspect(err)) }),
  )
  Ok(list.map(active, hot_rollout.continue(rollout_deps(deps), _)))
}

fn rollout_deps(deps: Deps) -> hot_rollout.RolloutDeps {
  hot_rollout.RolloutDeps(
    db: deps.db,
    node_agent_client: deps.node_agent_client,
    restart_instance: deps.restart_instance,
    on_needs_cold_redeploy: deps.on_needs_cold_redeploy,
    poll_interval_ms: deps.poll_interval_ms,
    attempt_timeout_ms: deps.attempt_timeout_ms,
    vm_stop_timeout_ms: deps.vm_stop_timeout_ms,
  )
}

/// The deploy lock, the cooldown after a rollback, and - unless `force` -
/// never automatically retrying a release that already rolled back.
pub fn may_start(
  deps: Deps,
  placement: placements.Placement,
  new_release_id: ReleaseId,
  force: Bool,
) -> Result(Nil, HotDeployError) {
  let persistence = fn(err) { PersistenceFailed(string.inspect(err)) }
  use active <- result.try(
    hot_deploys.list_active(deps.db) |> result.map_error(persistence),
  )
  use recent <- result.try(
    hot_deploys.recent_rollbacks(
      deps.db,
      placement.id,
      deps.rollback_cooldown_seconds,
    )
    |> result.map_error(persistence),
  )
  use failed_before <- result.try(
    hot_deploys.failed_rollouts_to(deps.db, placement.id, new_release_id)
    |> result.map_error(persistence),
  )
  case list.any(active, fn(d) { d.placement_id == placement.id }) {
    True -> Error(RolloutInProgress)
    False ->
      case recent > 0, failed_before > 0 && !force {
        True, _ -> Error(InCooldown)
        False, True -> Error(ReleaseRolledBackBefore)
        False, False -> Ok(Nil)
      }
  }
}

/// Diffs the two releases, builds the new release's image and the
/// upgrade package, and records the rollout (taking the deploy lock).
fn prepare_rollout(
  deps: Deps,
  placement: placements.Placement,
  release_app: String,
  old_release: releases.Release,
  new_release: releases.Release,
) -> Result(hot_deploys.HotDeploy, HotDeployError) {
  use old_dir <- result.try(fetch_and_extract(deps.storage, old_release))
  use new_dir <- result.try(fetch_and_extract(deps.storage, new_release))
  use Nil <- result.try(
    stage_guest_agent(new_dir, deps.guest_agent_source)
    |> result.map_error(StageGuestAgentFailed),
  )

  let work_dir = "/tmp/gooey-hotupgrade-" <> uuid.v4_string()
  use report <- result.try(
    hotupgrade.diff_releases(
      old_shipment_dir: old_dir,
      new_shipment_dir: new_dir,
      release_app:,
      work_dir:,
    )
    |> result.map_error(DiffFailed),
  )

  case report.verdict {
    hotupgrade.RequiresColdDeploy(blocking) -> Error(BlockedByDiff(blocking))
    hotupgrade.Upgradable -> {
      use new_vsn <- result.try(
        app_vsn(report, release_app, fn(r) { r.new_vsn }),
      )
      use old_vsn <- result.try(
        app_vsn(report, release_app, fn(r) { r.old_vsn }),
      )
      use _image <- result.try(
        rootfs_image.build_and_record(
          deps.db,
          rootfs_image.Builder(
            deps.storage,
            deps.build_rootfs,
            deps.rootfs_image_url,
          ),
          new_release.id,
          new_dir,
        )
        |> result.map_error(RootfsImageFailed),
      )
      use package_ref <- result.try(build_and_upload_package(
        deps,
        report,
        work_dir,
        release_app,
        new_vsn,
        new_release.id,
      ))

      hot_deploys.create(
        deps.db,
        hot_deploys.NewHotDeploy(
          placement_id: placement.id,
          from_release_id: old_release.id,
          to_release_id: new_release.id,
          release_app:,
          from_vsn: old_vsn,
          to_vsn: new_vsn,
          package_source: package_ref.source,
          package_sha256: package_ref.sha256,
        ),
      )
      |> result.map_error(fn(err) {
        case err {
          hot_deploys.AlreadyActive -> RolloutInProgress
          hot_deploys.CreateFailed(e) -> PersistenceFailed(string.inspect(e))
        }
      })
    }
  }
}

fn app_vsn(
  report: hotupgrade.Report,
  release_app: String,
  pick: fn(hotupgrade.AppReport) -> Option(String),
) -> Result(String, HotDeployError) {
  case list.find(report.apps, fn(r) { r.app == release_app }) {
    Error(_) -> Error(ReleaseAppVersionMissing(release_app))
    Ok(app_report) ->
      case pick(app_report) {
        Some(vsn) -> Ok(vsn)
        None -> Error(ReleaseAppVersionMissing(release_app))
      }
  }
}

fn running_instances_on(
  db: pog.Connection,
  placement_id: ids.PlacementId,
  release_id: ReleaseId,
) -> Result(List(instances.Instance), HotDeployError) {
  use all <- result.try(
    instances.list_for_placement(db, placement_id)
    |> result.map_error(fn(err) { PersistenceFailed(string.inspect(err)) }),
  )
  Ok(
    list.filter(all, fn(instance) {
      instance.status == instances.Running && instance.release_id == release_id
    }),
  )
}

type PackageRef {
  PackageRef(source: String, sha256: String)
}

fn build_and_upload_package(
  deps: Deps,
  report: hotupgrade.Report,
  work_dir: String,
  release_app: String,
  new_vsn: String,
  new_release_id: ReleaseId,
) -> Result(PackageRef, HotDeployError) {
  let tar_path = "/tmp/gooey-hotupgrade-pkg-" <> uuid.v4_string() <> ".tar.gz"
  use Nil <- result.try(
    package_upgrade(
      report,
      work_dir,
      release_app,
      new_vsn,
      deps.gate_config,
      tar_path,
    )
    |> result.map_error(PackageFailed),
  )
  use bytes <- result.try(
    simplifile.read_bits(tar_path)
    |> result.map_error(fn(err) {
      PackageUploadFailed(simplifile.describe_error(err))
    }),
  )
  let sha256 = sha256_hex(bytes)
  let key =
    "hot-upgrade-packages/"
    <> ids.release_id_to_string(new_release_id)
    <> "-"
    <> string.slice(sha256, 0, 16)
    <> ".tar.gz"
  use Nil <- result.try(
    artifact_storage.upload(deps.storage, local_path: tar_path, key:)
    |> result.map_error(fn(err) {
      PackageUploadFailed(storage_error_reason(err))
    }),
  )
  let _ = simplifile.delete(tar_path)
  Ok(PackageRef(source: deps.package_url(deps.storage, key), sha256:))
}

fn fetch_built_release(
  db: pog.Connection,
  release_id: ReleaseId,
) -> Result(releases.Release, HotDeployError) {
  case releases.get_by_id(db, release_id) {
    Error(err) -> Error(ReleaseNotFound(string.inspect(err)))
    Ok(release) ->
      case release.status {
        releases.Built -> Ok(release)
        other -> Error(ReleaseNotBuilt(other))
      }
  }
}

fn fetch_and_extract(
  storage: StorageConfig,
  release: releases.Release,
) -> Result(String, HotDeployError) {
  let download_path = "/tmp/gooey-hotupgrade-artifact-" <> uuid.v4_string()
  use Nil <- result.try(
    artifact_storage.download(
      storage,
      key: release.artifact_ref,
      local_path: download_path,
    )
    |> result.map_error(fn(err) {
      ArtifactFetchFailed(storage_error_reason(err))
    }),
  )
  use bytes <- result.try(
    simplifile.read_bits(download_path)
    |> result.map_error(fn(err) {
      ArtifactFetchFailed(simplifile.describe_error(err))
    }),
  )
  let _ = simplifile.delete(download_path)

  let extract_dir = "/tmp/gooey-hotupgrade-extracted-" <> uuid.v4_string()
  use Nil <- result.try(
    simplifile.create_directory_all(extract_dir)
    |> result.map_error(fn(err) {
      ArtifactFetchFailed(simplifile.describe_error(err))
    }),
  )
  use Nil <- result.try(
    tar_ffi.extract(bytes, extract_dir) |> result.map_error(ArtifactFetchFailed),
  )
  Ok(extract_dir)
}

fn storage_error_reason(error: artifact_storage.StorageError) -> String {
  case error {
    artifact_storage.ClientNotFound -> "mc (MinIO client) is not available"
    artifact_storage.CommandFailed(code, output) ->
      "mc exited " <> string.inspect(code) <> ": " <> output
    artifact_storage.StorageTimedOut -> "storage operation timed out"
  }
}

fn sha256_hex(bytes: BitArray) -> String {
  crypto.hash(crypto.Sha256, bytes)
  |> bit_array.base16_encode
  |> string.lowercase
}
