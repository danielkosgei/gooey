//// Wires together the pieces of a "cold" deploy: no live-code-swap -
//// boot a brand-new microVM running the target release, wait for it
//// to report healthy, and only then treat it as this app's current
//// instance in this region (see `docs/data-model.md` §1a for the
//// workflow this implements). "Cold" is the contrast to the separate,
//// backlogged hot-upgrade path (§1b), which pushes new code into an
//// already-running BEAM process instead of booting a new one.
////
//// A plain function (`deploy_cold`), not an actor - matching
//// `build/orchestrate.gleam`'s own shape for the analogous "run the
//// whole build pipeline" entry point. Nothing calls either one yet:
//// `control_plane/api.gleam` is still a placeholder (no HTTP/CLI
//// trigger exists), so both are library functions a future API layer
//// (or, today, `test/control_plane/deploy_test.gleam`) calls directly.
////
//// **Where this deviates from the task brief's own assumptions, and
//// why** (found by reading the actual "Done" dependencies' own code
//// and docs, not guessed):
////
////   - "call into the node agent via the distributed Erlang link" -
////     doesn't exist. `node-agent/docs/design.md` §1a says outright
////     that node-agent stays plain Rust and talks HTTP, precisely
////     because joining distributed Erlang from a non-BEAM process
////     isn't a thing - see `deploy/node_agent_client.gleam`'s own doc
////     comment for the full story. This module calls that HTTP
////     client instead.
////   - The rootfs image node-agent boots is per-*release*, not a
////     generic shared image - `image-pipeline/init/src/main.rs` execs
////     `/release/entrypoint.sh` directly, baked in by
////     `image-pipeline/rootfs/build-rootfs.sh` at image-build time.
////     `deploy/rootfs_builder.gleam` wraps that build as an injectable
////     step for exactly this reason - see that module's own doc
////     comment for why it isn't exercised for real in this repo's own
////     dev/CI sandbox.
////   - "Cut over traffic" - no edge proxy exists yet to hand traffic
////     to. Cutover here means what the data model itself already
////     tracks: the new instance(s) reach `Running` and any instance
////     that was `Running` under the same `Placement` before this
////     deploy moves to `Draining`. A future edge proxy reads exactly
////     this state (`instances.status`) rather than this module owning
////     any routing/proxy logic itself.
////   - Health-check gating polls node-agent's own `GET /vms/:id`
////     status until it settles on `Running` (or gives up). A deeper
////     app-level HTTP/TCP probe against the guest itself - closer to
////     what the brief originally suggested - isn't reachable *at all*
////     from the control plane yet: `node-agent/docs/design.md` §4
////     documents that VM-to-mesh routing (`AllowedIPs` covering a
////     node's VM `/24`) isn't wired up. Node-agent's own process-exit
////     monitoring (`starting`/`running`/`crashed`/`stopped`) is the
////     best available signal until that gap closes.

import control_plane/build/artifact_storage.{type StorageConfig}
import control_plane/build/tar_ffi
import control_plane/deploy/node_agent_client.{type Client}
import control_plane/deploy/rootfs_builder.{type Build}
import control_plane/deploy/rootfs_image.{type ImageRef}
import control_plane/hot_upgrade
import control_plane/persistence/ids.{
  type ApplicationId, type InstanceId, type NodeId, type RegionId,
  type ReleaseId,
}
import control_plane/persistence/instances
import control_plane/persistence/nodes
import control_plane/persistence/placements
import control_plane/persistence/releases
import control_plane/scheduling
import control_plane/scheduling/placement
import envoy
import gleam/dict
import gleam/erlang/process.{type Subject}
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import pog
import simplifile
import youid/uuid

/// node-agent's own default (`NODE_AGENT_LISTEN_ADDR=0.0.0.0:7777` -
/// see node-agent/src/config.rs). No per-node override column exists
/// on `Node` today, so every node's agent is assumed to listen here -
/// a real, minor scope limit (would need a schema column) rather than
/// something this task had a reason to add.
pub const node_agent_port = 7777

/// A node with no `max_vms` policy anywhere to read (node-agent's own
/// docs/design.md §1c: "nothing in this agent currently rejects a
/// start_vm call... not designing that policy now") is treated as
/// effectively unbounded on VM *count* specifically - CPU/memory are
/// the real, meaningful constraints `placement.gleam` already enforces
/// per node; this just avoids a made-up VM-count cap doing anything
/// surprising until a real capacity policy exists.
pub const default_max_vms_per_node = 1000

pub type PlatformImages {
  /// The kernel and shared erts-drive images - identical for every
  /// deploy on every node (see `image-pipeline/docs/design.md`), so
  /// unlike the rootfs these are simple, static, externally-configured
  /// references rather than something this module builds per deploy.
  PlatformImages(
    kernel_source: String,
    kernel_sha256: String,
    erts_source: String,
    erts_sha256: String,
  )
}

/// Reads `GOOEY_KERNEL_{SOURCE,SHA256}` / `GOOEY_ERTS_{SOURCE,SHA256}` -
/// wherever image-pipeline's own build output ends up published is
/// genuinely outside this task's scope (image-pipeline's job was to
/// produce a working build *pipeline*, not stand up an artifact CDN),
/// so this is the same "externally configured, fail loudly if unset"
/// pattern as `artifact_storage.config_from_env`.
pub fn platform_images_from_env() -> Result(PlatformImages, String) {
  use kernel_source <- result.try(require_env("GOOEY_KERNEL_SOURCE"))
  use kernel_sha256 <- result.try(require_env("GOOEY_KERNEL_SHA256"))
  use erts_source <- result.try(require_env("GOOEY_ERTS_SOURCE"))
  use erts_sha256 <- result.try(require_env("GOOEY_ERTS_SHA256"))
  Ok(PlatformImages(kernel_source:, kernel_sha256:, erts_source:, erts_sha256:))
}

fn require_env(name: String) -> Result(String, String) {
  envoy.get(name) |> result.replace_error("missing required env var " <> name)
}

pub type Deps {
  Deps(
    db: pog.Connection,
    storage: StorageConfig,
    scheduler: Subject(scheduling.Message),
    platform_images: PlatformImages,
    build_rootfs: Build,
    /// Turns a just-uploaded rootfs image's storage key into the URL
    /// node-agent's own `image_cache.rs` fetches it from -
    /// `default_rootfs_image_url` (this module's own production
    /// default) constructs a path-style URL against `storage`'s own
    /// endpoint (see that function's own doc comment on the real,
    /// flagged assumption this makes). Overridable for the same
    /// cross-network reason as `node_agent_client`: a test's node-agent
    /// runs in a separate container that can't necessarily resolve
    /// `storage`'s endpoint the same way this process can.
    rootfs_image_url: fn(StorageConfig, String) -> String,
    /// Builds the client used to reach a chosen node's node-agent -
    /// `mesh_ip_node_agent_client` (this module's own production
    /// default) points at `node.mesh_ip:7777`, the node's real
    /// WireGuard overlay address. Overridable because a test's "node"
    /// is a DB fixture row with a real, computed-but-unreachable
    /// overlay IP (see `control_plane/wireguard.gleam`) pointing
    /// nowhere a test node-agent container actually listens - the same
    /// "inject the boundary that needs an unavailable resource"
    /// pattern as `rootfs_builder.Build`.
    node_agent_client: fn(nodes.Node) -> Client,
    /// Together, the health-check poll budget - see `wait_for_healthy`.
    /// Callers choose these explicitly (rather than a hardcoded
    /// constant) so a test can use a fast, tight budget while a real
    /// deploy uses a generous one; both are the same code path either
    /// way.
    health_check_max_attempts: Int,
    health_check_initial_delay_ms: Int,
    /// Path to `priv/guest_agent/gooey_upgrade_agent.erl`'s source -
    /// see `hot_upgrade.stage_guest_agent`, called on every cold
    /// deploy (not just hot-upgrade ones) so a release is already
    /// hot-upgrade-ready the moment it's running, rather than only
    /// apps that happen to go through `hot_upgrade.deploy_hot` first.
    guest_agent_source: String,
  )
}

/// The production default for `Deps.node_agent_client` - the node's own
/// WireGuard overlay address, on node-agent's default port.
pub fn mesh_ip_node_agent_client(node: nodes.Node) -> Client {
  node_agent_client.client(node.mesh_ip, node_agent_port)
}

pub type DeployError {
  ReleaseNotFound(reason: String)
  ReleaseNotBuilt(status: releases.ReleaseStatus)
  ArtifactFetchFailed(reason: String)
  StageGuestAgentFailed(hot_upgrade.StageError)
  RootfsBuildFailed(rootfs_builder.BuildError)
  RootfsUploadFailed(reason: String)
  PlacementFailed(placement.PlacementError)
  ProvisioningFailed(node_id: NodeId, reason: node_agent_client.ClientError)
  HealthCheckFailed(node_id: NodeId, vm_id: String)
  PersistenceFailed(reason: String)
  InstanceNotFound(reason: String)
  /// `restart_instance` only restarts an instance that is `Stopped` or
  /// `Failed` - anything else is either still running or on its way out.
  InstanceNotRestartable(status: instances.InstanceStatus)
}

pub type DeployOutcome {
  DeployOutcome(
    placement: placements.Placement,
    instances: List(instances.Instance),
  )
}

/// Runs one cold deploy of `release_id` for `app_id` in `region_id`,
/// end to end: fetch the built release's artifact, pick `replica_count`
/// nodes via the scheduler, build and upload that release's rootfs
/// image, provision each chosen node through node-agent, gate on
/// health, and cut over (draining whatever was previously `Running`
/// under this app+region). A failure anywhere after a successful
/// placement decision releases that reservation back to the scheduler
/// and leaves any already-`Running` previous instance untouched - this
/// module never cuts over on a failed deploy.
pub fn deploy_cold(
  deps: Deps,
  app_id: ApplicationId,
  region_id: RegionId,
  release_id: ReleaseId,
  replica_count: Int,
  resources: placement.ResourceRequirements,
) -> Result(DeployOutcome, DeployError) {
  use release <- result.try(fetch_built_release(deps.db, release_id))
  use Nil <- result.try(sync_scheduler_capacity(deps.db, deps.scheduler))
  use decision <- result.try(
    scheduling.request_placement(
      deps.scheduler,
      placement.PlacementRequest(
        app_id:,
        region_affinity: placement.SpecificRegions([region_id]),
        resources:,
        replica_count:,
      ),
    )
    |> result.map_error(PlacementFailed),
  )

  case
    deploy_after_placement(
      deps,
      app_id,
      region_id,
      release,
      release_id,
      decision,
      resources,
      replica_count,
    )
  {
    Ok(outcome) -> Ok(outcome)
    Error(err) -> {
      // Whatever this attempt reserved is not, in fact, going to end
      // up running - give it back rather than leaking a permanent
      // reservation over a failed deploy.
      scheduling.release_capacity(deps.scheduler, decision, resources)
      Error(err)
    }
  }
}

fn deploy_after_placement(
  deps: Deps,
  app_id: ApplicationId,
  region_id: RegionId,
  release: releases.Release,
  release_id: ReleaseId,
  decision: placement.PlacementDecision,
  resources: placement.ResourceRequirements,
  replica_count: Int,
) -> Result(DeployOutcome, DeployError) {
  use release_dir <- result.try(fetch_release_artifact(deps.storage, release))
  let stage_result =
    hot_upgrade.stage_guest_agent(release_dir, deps.guest_agent_source)
    |> result.map_error(StageGuestAgentFailed)
  use Nil <- result.try(case stage_result {
    Error(err) -> {
      let _ = simplifile.delete(release_dir)
      Error(err)
    }
    Ok(Nil) -> Ok(Nil)
  })
  let rootfs_result =
    rootfs_image.build_and_record(
      deps.db,
      image_builder(deps),
      release_id,
      release_dir,
    )
    |> result.map_error(image_error)
  let _ = simplifile.delete(release_dir)
  use rootfs_ref <- result.try(rootfs_result)

  use placement_row <- result.try(
    placements.upsert(deps.db, app_id, region_id, release_id, replica_count)
    |> result.map_error(fn(err) { PersistenceFailed(string.inspect(err)) }),
  )

  use new_instances <- result.try(provision_all(
    deps,
    placement_row,
    decision,
    release_id,
    resources,
    rootfs_ref,
  ))

  drain_old_instances(deps.db, placement_row, new_instances)
  Ok(DeployOutcome(placement_row, new_instances))
}

fn fetch_built_release(
  db: pog.Connection,
  release_id: ReleaseId,
) -> Result(releases.Release, DeployError) {
  case releases.get_by_id(db, release_id) {
    Error(err) -> Error(ReleaseNotFound(string.inspect(err)))
    Ok(release) ->
      case release.status {
        releases.Built -> Ok(release)
        other -> Error(ReleaseNotBuilt(other))
      }
  }
}

/// Populates the scheduler's capacity view from persistence right
/// before every placement decision - the explicit re-validation the
/// task brief's own "stale capacity" risk calls for, rather than
/// trusting whatever the actor last saw.
///
/// **Known limitation, not silently accepted**: `available_cpu_
/// millicores`/`available_memory_mb` are always reset to each node's
/// full static capacity here - this resync correctly recovers a
/// node's *VM-count* state from persistence (via `instances.
/// count_active_by_node`), but not its CPU/memory reservations, since
/// `Instance` rows don't record what resources they were originally
/// granted (no such column exists). Within one running scheduler-actor
/// lifetime this doesn't matter - `scheduling.gleam`'s own reserve-on-
/// success already tracks CPU/memory correctly in memory, and this
/// resync only ever *adds* nodes/refreshes VM counts, never called
/// mid-deploy. It only under-protects immediately after a control-
/// plane restart, before the in-memory view has caught back up. A real
/// fix needs either a resource-requirements column on `Instance` or
/// full per-node metrics collection (the soft-dependency task this
/// task's own brief flagged as possibly not built yet) - out of scope
/// here.
pub fn sync_scheduler_capacity(
  db: pog.Connection,
  scheduler: Subject(scheduling.Message),
) -> Result(Nil, DeployError) {
  use all_nodes <- result.try(
    nodes.list_all(db)
    |> result.map_error(fn(err) { PersistenceFailed(string.inspect(err)) }),
  )
  use active_counts <- result.try(
    instances.count_active_by_node(db)
    |> result.map_error(fn(err) { PersistenceFailed(string.inspect(err)) }),
  )

  all_nodes
  |> list.filter(fn(node) {
    node.decommissioned_at == None && node.health_status == nodes.Healthy
  })
  |> list.each(fn(node) {
    let active = dict.get(active_counts, node.id) |> result.unwrap(0)
    scheduling.set_node_capacity(
      scheduler,
      placement.NodeCapacity(
        node_id: node.id,
        region_id: node.region_id,
        total_cpu_millicores: node.cpu_millicores,
        available_cpu_millicores: node.cpu_millicores,
        total_memory_mb: node.memory_mb,
        available_memory_mb: node.memory_mb,
        current_vm_count: active,
        max_vms: default_max_vms_per_node,
      ),
    )
  })
  Ok(Nil)
}

fn fetch_release_artifact(
  storage: StorageConfig,
  release: releases.Release,
) -> Result(String, DeployError) {
  let download_path = "/tmp/gooey-deploy-artifact-" <> uuid.v4_string()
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

  let extract_dir = "/tmp/gooey-deploy-extracted-" <> uuid.v4_string()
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

fn image_builder(deps: Deps) -> rootfs_image.Builder {
  rootfs_image.Builder(deps.storage, deps.build_rootfs, deps.rootfs_image_url)
}

fn image_error(error: rootfs_image.ImageError) -> DeployError {
  case error {
    rootfs_image.BuildFailed(reason) -> RootfsBuildFailed(reason)
    rootfs_image.UploadFailed(reason) -> RootfsUploadFailed(reason)
    rootfs_image.RecordFailed(reason) -> PersistenceFailed(reason)
  }
}

/// **Assumption flagged rather than guessed**: this constructs a
/// path-style URL against the *same* endpoint `mc` already uses for
/// upload/download, which only works if the bucket allows anonymous
/// GET - node-agent's own `image_cache.rs` fetcher is a bare `http://`
/// GET with no auth/signing at all (verified directly against its
/// source, not assumed). A production deployment needs either a public
/// bucket policy for this prefix or node-agent's fetcher extended to
/// support signed requests - a real, separate infra decision, not made
/// here.
pub fn default_rootfs_image_url(storage: StorageConfig, key: String) -> String {
  storage.endpoint <> "/" <> storage.bucket <> "/" <> key
}

type ProvisionedInstance {
  ProvisionedInstance(
    instance: instances.Instance,
    client: Client,
    vm_id: String,
  )
}

fn provision_all(
  deps: Deps,
  placement_row: placements.Placement,
  decision: placement.PlacementDecision,
  release_id: ReleaseId,
  resources: placement.ResourceRequirements,
  rootfs_ref: ImageRef,
) -> Result(List(instances.Instance), DeployError) {
  case
    provision_loop(
      deps,
      placement_row,
      decision.placements,
      release_id,
      resources,
      rootfs_ref,
      [],
    )
  {
    Ok(provisioned) -> Ok(list.map(provisioned, fn(p) { p.instance }))
    Error(#(err, started)) -> {
      rollback_started(deps, started)
      Error(err)
    }
  }
}

fn provision_loop(
  deps: Deps,
  placement_row: placements.Placement,
  remaining: List(placement.NodePlacement),
  release_id: ReleaseId,
  resources: placement.ResourceRequirements,
  rootfs_ref: ImageRef,
  acc: List(ProvisionedInstance),
) -> Result(
  List(ProvisionedInstance),
  #(DeployError, List(ProvisionedInstance)),
) {
  case remaining {
    [] -> Ok(list.reverse(acc))
    [chosen, ..rest] ->
      case
        provision_one(
          deps,
          placement_row,
          chosen,
          release_id,
          resources,
          rootfs_ref,
        )
      {
        Ok(provisioned) ->
          provision_loop(
            deps,
            placement_row,
            rest,
            release_id,
            resources,
            rootfs_ref,
            [provisioned, ..acc],
          )
        Error(err) -> Error(#(err, acc))
      }
  }
}

fn provision_one(
  deps: Deps,
  placement_row: placements.Placement,
  chosen: placement.NodePlacement,
  release_id: ReleaseId,
  resources: placement.ResourceRequirements,
  rootfs_ref: ImageRef,
) -> Result(ProvisionedInstance, DeployError) {
  use node <- result.try(
    nodes.get_by_id(deps.db, chosen.node_id)
    |> result.map_error(fn(err) { PersistenceFailed(string.inspect(err)) }),
  )
  use instance <- result.try(
    instances.create(deps.db, placement_row.id, chosen.node_id, release_id)
    |> result.map_error(fn(err) { PersistenceFailed(string.inspect(err)) }),
  )

  let client = deps.node_agent_client(node)
  let vm_id = ids.instance_id_to_string(instance.id)
  let vm_config = vm_config(deps, vm_id, rootfs_ref, resources)

  case node_agent_client.start_vm(client, vm_config) {
    Error(err) -> {
      let _ = instances.update_status(deps.db, instance.id, instances.Failed)
      Error(ProvisioningFailed(chosen.node_id, err))
    }
    Ok(_status) ->
      case
        wait_for_healthy(
          client,
          vm_id,
          deps.health_check_max_attempts,
          deps.health_check_initial_delay_ms,
        )
      {
        Ok(Nil) ->
          case
            instances.update_status(deps.db, instance.id, instances.Running)
          {
            Ok(running_instance) ->
              Ok(ProvisionedInstance(running_instance, client, vm_id))
            Error(err) -> Error(PersistenceFailed(string.inspect(err)))
          }
        Error(Nil) -> {
          let _ = node_agent_client.stop_vm(client, vm_id, force: True)
          let _ =
            instances.update_status(deps.db, instance.id, instances.Failed)
          Error(HealthCheckFailed(chosen.node_id, vm_id))
        }
      }
  }
}

fn vm_config(
  deps: Deps,
  vm_id: String,
  rootfs_ref: ImageRef,
  resources: placement.ResourceRequirements,
) -> node_agent_client.VmConfig {
  node_agent_client.VmConfig(
    vm_id:,
    kernel_source: deps.platform_images.kernel_source,
    kernel_sha256: deps.platform_images.kernel_sha256,
    rootfs_source: rootfs_ref.source,
    rootfs_sha256: rootfs_ref.sha256,
    erts_source: deps.platform_images.erts_source,
    erts_sha256: deps.platform_images.erts_sha256,
    vcpu_count: millicores_to_vcpus(resources.cpu_millicores),
    mem_size_mib: resources.memory_mb,
  )
}

pub type RestartOutcome {
  RestartOutcome(instance: instances.Instance, rootfs: ImageRef)
}

/// Boots a `Stopped` or `Failed` instance again, in place: same node,
/// same VM id, on the release the instance is on *now* - after a hot
/// upgrade that is the upgraded release (`hot_upgrade.deploy_hot` moves
/// `Instance.release_id` only once an upgrade is permanent), never the
/// one the instance was first deployed with. Boots that release's
/// recorded image (`rootfs_image`), building and recording it first if
/// none exists yet.
///
/// `resources` is passed in because `Instance` rows don't record what
/// they were started with (see `sync_scheduler_capacity`'s own note).
/// Doesn't touch scheduler reservations: the instance already holds its
/// slot on its node. Deciding *when* to restart (a crash-recovery
/// policy) is the caller's job.
pub fn restart_instance(
  deps: Deps,
  instance_id: InstanceId,
  resources: placement.ResourceRequirements,
) -> Result(RestartOutcome, DeployError) {
  use instance <- result.try(
    instances.get_by_id(deps.db, instance_id)
    |> result.map_error(fn(err) { InstanceNotFound(string.inspect(err)) }),
  )
  use Nil <- result.try(case instance.status {
    instances.Stopped | instances.Failed -> Ok(Nil)
    other -> Error(InstanceNotRestartable(other))
  })
  use rootfs <- result.try(release_rootfs(deps, instance.release_id))
  use node <- result.try(
    nodes.get_by_id(deps.db, instance.node_id)
    |> result.map_error(fn(err) { PersistenceFailed(string.inspect(err)) }),
  )
  use _ <- result.try(
    instances.update_status(deps.db, instance.id, instances.Starting)
    |> result.map_error(fn(err) { PersistenceFailed(string.inspect(err)) }),
  )

  let client = deps.node_agent_client(node)
  let vm_id = ids.instance_id_to_string(instance.id)
  case
    node_agent_client.start_vm(
      client,
      vm_config(deps, vm_id, rootfs, resources),
    )
  {
    Error(err) -> {
      let _ = instances.update_status(deps.db, instance.id, instances.Failed)
      Error(ProvisioningFailed(instance.node_id, err))
    }
    Ok(_status) ->
      case
        wait_for_healthy(
          client,
          vm_id,
          deps.health_check_max_attempts,
          deps.health_check_initial_delay_ms,
        )
      {
        Ok(Nil) ->
          instances.update_status(deps.db, instance.id, instances.Running)
          |> result.map(RestartOutcome(_, rootfs))
          |> result.map_error(fn(err) { PersistenceFailed(string.inspect(err)) })
        Error(Nil) -> {
          let _ = node_agent_client.stop_vm(client, vm_id, force: True)
          let _ =
            instances.update_status(deps.db, instance.id, instances.Failed)
          Error(HealthCheckFailed(instance.node_id, vm_id))
        }
      }
  }
}

/// The recorded image for `release_id`, or - for a release deployed
/// before images were recorded - one built from its artifact now.
fn release_rootfs(
  deps: Deps,
  release_id: ReleaseId,
) -> Result(ImageRef, DeployError) {
  case rootfs_image.recorded(deps.db, release_id) {
    Error(err) -> Error(image_error(err))
    Ok(Some(image)) -> Ok(image)
    Ok(None) -> {
      use release <- result.try(fetch_built_release(deps.db, release_id))
      use release_dir <- result.try(fetch_release_artifact(
        deps.storage,
        release,
      ))
      let built = {
        use Nil <- result.try(
          hot_upgrade.stage_guest_agent(release_dir, deps.guest_agent_source)
          |> result.map_error(StageGuestAgentFailed),
        )
        rootfs_image.build_and_record(
          deps.db,
          image_builder(deps),
          release_id,
          release_dir,
        )
        |> result.map_error(image_error)
      }
      let _ = simplifile.delete(release_dir)
      built
    }
  }
}

/// `mem_size_mib` is passed through as-is (this module's own
/// `ResourceRequirements.memory_mb` and node-agent's own
/// `mem_size_mib` are both MB-scale integers, treated as
/// interchangeable here rather than distinguishing MB from MiB, a
/// deliberately simplified conversion). `vcpu_count` is a ceiling
/// division of millicores by 1000, floored at 1 - Firecracker has no
/// notion of fractional vCPUs.
fn millicores_to_vcpus(cpu_millicores: Int) -> Int {
  case cpu_millicores <= 0 {
    True -> 1
    False -> { cpu_millicores + 999 } / 1000
  }
}

/// Polls node-agent's `GET /vms/:id` until it reports `Running`
/// (success), `Crashed`/`Stopped` (an immediate failure - retrying a
/// status that means the VM isn't coming back on its own wastes the
/// whole budget waiting for nothing), or the attempt budget is
/// exhausted (failure - see this module's own doc comment on why this
/// specific signal, not a deeper app-level probe, is what's available
/// today). Backoff doubles each attempt, capped, rather than a fixed
/// interval - a VM that's slow because the node itself is briefly
/// under load shouldn't be hammered with polls at a fixed short
/// interval the whole time.
fn wait_for_healthy(
  client: Client,
  vm_id: String,
  max_attempts: Int,
  initial_delay_ms: Int,
) -> Result(Nil, Nil) {
  wait_for_healthy_loop(client, vm_id, 1, max_attempts, initial_delay_ms)
}

const health_check_max_delay_ms = 5000

fn wait_for_healthy_loop(
  client: Client,
  vm_id: String,
  attempt: Int,
  max_attempts: Int,
  delay_ms: Int,
) -> Result(Nil, Nil) {
  case node_agent_client.get_vm_status(client, vm_id) {
    Ok(node_agent_client.Running) -> Ok(Nil)
    Ok(node_agent_client.Crashed(_)) -> Error(Nil)
    Ok(node_agent_client.Stopped) -> Error(Nil)
    _ ->
      case attempt >= max_attempts {
        True -> Error(Nil)
        False -> {
          process.sleep(delay_ms)
          wait_for_healthy_loop(
            client,
            vm_id,
            attempt + 1,
            max_attempts,
            next_delay(delay_ms),
          )
        }
      }
  }
}

fn next_delay(current_ms: Int) -> Int {
  case current_ms * 2 > health_check_max_delay_ms {
    True -> health_check_max_delay_ms
    False -> current_ms * 2
  }
}

/// Undoes whatever `provision_loop` had already started before hitting
/// a failure further down the list - stops each VM (force, since
/// there's no reason to wait for a graceful drain on a deploy attempt
/// that's being abandoned) and marks its instance `Failed`. Never
/// touches anything outside this attempt.
fn rollback_started(deps: Deps, started: List(ProvisionedInstance)) -> Nil {
  list.each(started, fn(provisioned) {
    let _ =
      node_agent_client.stop_vm(
        provisioned.client,
        provisioned.vm_id,
        force: True,
      )
    let _ =
      instances.update_status(
        deps.db,
        provisioned.instance.id,
        instances.Failed,
      )
    Nil
  })
}

/// The actual "cutover": any instance that was `Running` under this
/// placement *before* this deploy - i.e. not one of the instances this
/// deploy itself just created - moves to `Draining`. Deliberately not
/// stopped/deprovisioned immediately: the task brief's own gotcha
/// calls for a hook rather than a hardcoded "kill immediately," since
/// the later connection-draining task needs a grace-period window to
/// exist at all. Sweeping `Draining` instances to actually stop them
/// (immediately, or after a grace period) is that later task's job,
/// not built here.
fn drain_old_instances(
  db: pog.Connection,
  placement_row: placements.Placement,
  new_instances: List(instances.Instance),
) -> Nil {
  let new_ids = list.map(new_instances, fn(instance) { instance.id })
  case instances.list_for_placement(db, placement_row.id) {
    Error(_) -> Nil
    Ok(all_instances) ->
      all_instances
      |> list.filter(fn(instance) {
        instance.status == instances.Running
        && !list.contains(new_ids, instance.id)
      })
      |> list.each(fn(instance) {
        let _ = instances.update_status(db, instance.id, instances.Draining)
        Nil
      })
  }
}

fn storage_error_reason(error: artifact_storage.StorageError) -> String {
  case error {
    artifact_storage.ClientNotFound -> "mc (MinIO client) is not available"
    artifact_storage.CommandFailed(code, output) ->
      "mc exited " <> string.inspect(code) <> ": " <> output
    artifact_storage.StorageTimedOut -> "storage operation timed out"
  }
}
