//// The real, end-to-end smoke test this task's own brief asks for:
//// push a sample app's built release through the whole cold-deploy
//// pipeline - fetch the artifact, pick a node, provision it through a
//// real node-agent, gate on health, cut over - and confirm it ends up
//// `Running`. Deliberately scoped as a smoke test, not a comprehensive
//// suite (the task brief explicitly calls out a separate, later
//// backlog task for that): a handful of real scenarios, not exhaustive
//// coverage of every edge case (`scheduling/placement_test.gleam` and
//// `deploy/node_agent_client_test.gleam` already own the exhaustive
//// coverage for their own pieces).
////
//// Real all the way through except the two pieces this repo's own
//// dev/CI sandbox genuinely cannot run (documented, not silently
//// mocked - see `deploy/rootfs_builder.gleam` and
//// `deploy/node_agent_client_test.gleam`'s own doc comments for why):
////
////   - `firecracker`/KVM itself - the node-agent this test talks to
////     over real HTTP runs against a stand-in Firecracker API instead
////     (`NODE_AGENT_TEST_HOST`/`NODE_AGENT_TEST_PORT`, same container
////     `node_agent_client_test.gleam` uses).
////   - Building a real per-release rootfs image - needs a toolchain
////     (statically-linked busybox, a vendored Erlang/OTP build) this
////     sandbox hasn't built. A fake `Build` writes the same fixed
////     bytes the node-agent test container already has staged
////     (`/var/lib/gooey/test-images/dummy`), and `Deps.rootfs_image_url`
////     is overridden to point there directly - the *real* upload to
////     Garage still happens (only the URL node-agent is told to fetch
////     from is overridden), it's just not what node-agent ends up
////     fetching from, since a separately-networked container can't
////     resolve `localhost` back to this test's own Garage the way
////     this test process itself can.
////
//// Everything else - persistence (`Placement`/`Instance` rows, real
//// Postgres), the scheduler actor (real reservation/release), the
//// artifact download+extract, and node-agent's own real HTTP surface
//// (real VM registry, real status transitions) - is exercised for
//// real, no mocks.

import control_plane/build/artifact_storage
import control_plane/build/tar_ffi
import control_plane/deploy
import control_plane/deploy/node_agent_client
import control_plane/deploy/rootfs_builder
import control_plane/deploy/rootfs_image
import control_plane/persistence/applications.{type Application}
import control_plane/persistence/fixtures
import control_plane/persistence/ids
import control_plane/persistence/instances
import control_plane/persistence/nodes
import control_plane/persistence/placements
import control_plane/persistence/regions.{type Region}
import control_plane/persistence/release_images
import control_plane/persistence/releases
import control_plane/persistence/test_support.{with_db}
import control_plane/scheduling
import control_plane/scheduling/placement
import envoy
import gleam/erlang/process
import gleam/int
import gleam/option.{Some}
import gleam/result
import gleam/string
import pog
import simplifile
import youid/uuid

pub fn a_fresh_cold_deploy_provisions_and_goes_live_test() {
  use db <- with_db()
  let deps = test_deps(db)

  let app = fixtures.application(db)
  let region = fixtures.region(db)
  let node = healthy_node(db, region, "deploy-fresh@node")
  let release = built_release_with_artifact(db, app, deps.storage)

  let assert Ok(outcome) =
    deploy.deploy_cold(
      deps,
      app.id,
      region.id,
      release.id,
      1,
      placement.ResourceRequirements(cpu_millicores: 500, memory_mb: 128),
    )

  assert outcome.placement.desired_release_id == release.id
  let assert [instance] = outcome.instances
  assert instance.node_id == node.id
  assert instance.status == instances.Running

  let assert Ok(fetched) = instances.get_by_id(db, instance.id)
  assert fetched.status == instances.Running

  // Prove it's really `Running` on the node-agent side too, not just
  // in this app's own bookkeeping.
  let client = test_node_agent_client()
  let vm_id = ids.instance_id_to_string(instance.id)
  let assert Ok(node_agent_client.Running) =
    node_agent_client.get_vm_status(client, vm_id)

  assert node_agent_client.stop_vm(client, vm_id, force: True) == Ok(Nil)
}

pub fn a_second_deploy_of_a_new_release_drains_the_previous_instance_test() {
  use db <- with_db()
  let deps = test_deps(db)

  let app = fixtures.application(db)
  let region = fixtures.region(db)
  let _node = healthy_node(db, region, "deploy-cutover@node")
  let first_release = built_release_with_artifact(db, app, deps.storage)
  let second_release = built_release_with_artifact(db, app, deps.storage)
  let resources =
    placement.ResourceRequirements(cpu_millicores: 100, memory_mb: 64)

  let assert Ok(first_outcome) =
    deploy.deploy_cold(deps, app.id, region.id, first_release.id, 1, resources)
  let assert [first_instance] = first_outcome.instances

  let assert Ok(second_outcome) =
    deploy.deploy_cold(deps, app.id, region.id, second_release.id, 1, resources)
  let assert [second_instance] = second_outcome.instances

  let assert Ok(drained) = instances.get_by_id(db, first_instance.id)
  assert drained.status == instances.Draining

  let assert Ok(live) = instances.get_by_id(db, second_instance.id)
  assert live.status == instances.Running

  let assert Ok(placement_row) =
    placements.get_for_app_region(db, app.id, region.id)
  assert placement_row.desired_release_id == second_release.id

  stop_test_vm(first_instance)
  stop_test_vm(second_instance)
}

/// The task brief's own explicit requirement: a failed deploy never
/// cuts over, and leaves whatever was already running alone. Here the
/// failure is at the placement step itself (asking for a second
/// replica when only one node exists) - simpler to construct
/// deterministically than a provisioning-time failure, and exercises
/// the same "no cutover" guarantee `deploy_cold`'s own top-level error
/// handling provides regardless of which step fails.
pub fn a_placement_failure_leaves_the_existing_deploy_untouched_test() {
  use db <- with_db()
  let deps = test_deps(db)

  let app = fixtures.application(db)
  let region = fixtures.region(db)
  let _node = healthy_node(db, region, "deploy-untouched@node")
  let release = built_release_with_artifact(db, app, deps.storage)
  let resources =
    placement.ResourceRequirements(cpu_millicores: 100, memory_mb: 64)

  let assert Ok(first_outcome) =
    deploy.deploy_cold(deps, app.id, region.id, release.id, 1, resources)
  let assert [instance] = first_outcome.instances

  // Only one node exists in this region - asking for 2 replicas can't
  // be satisfied.
  let assert Error(deploy.PlacementFailed(_)) =
    deploy.deploy_cold(deps, app.id, region.id, release.id, 2, resources)

  let assert Ok(untouched) = instances.get_by_id(db, instance.id)
  assert untouched.status == instances.Running

  stop_test_vm(instance)
}

/// A deeper failure than the placement step: the node is chosen, but
/// node-agent itself can't be reached (an unroutable client, injected
/// via `Deps.node_agent_client` - no real network flakiness needed to
/// construct this deterministically). Same "no cutover, capacity
/// released, instance marked failed" guarantee, exercised from a
/// different entry point than the placement-failure test above.
pub fn a_provisioning_failure_rolls_back_without_a_partial_deploy_test() {
  use db <- with_db()

  let app = fixtures.application(db)
  let region = fixtures.region(db)
  let _node = healthy_node(db, region, "deploy-unreachable@node")
  let storage = test_storage_config()
  let release = built_release_with_artifact(db, app, storage)

  let assert Ok(started) = scheduling.start()
  let deps =
    deploy.Deps(
      db:,
      storage:,
      scheduler: started.data,
      platform_images: test_platform_images(),
      build_rootfs: fake_build_rootfs,
      rootfs_image_url: fn(_storage, _key) { dummy_image_source },
      node_agent_client: fn(_node) { node_agent_client.client("127.0.0.1", 1) },
      health_check_max_attempts: 2,
      health_check_initial_delay_ms: 10,
      guest_agent_source: "priv/guest_agent/gooey_upgrade_agent.erl",
    )

  let assert Error(deploy.ProvisioningFailed(_, _)) =
    deploy.deploy_cold(
      deps,
      app.id,
      region.id,
      release.id,
      1,
      placement.ResourceRequirements(cpu_millicores: 100, memory_mb: 64),
    )

  let assert Ok(placement_row) =
    placements.get_for_app_region(db, app.id, region.id)
  assert placement_row.desired_release_id == release.id

  let assert Ok([only_instance]) =
    instances.list_for_placement(db, placement_row.id)
  assert only_instance.status == instances.Failed
}

/// The restart half of "a restart must not undo a hot upgrade": after a
/// permanent hot upgrade the instance's `release_id` names the new
/// release and that release's image is recorded (`hot_upgrade.deploy_hot`
/// records it before touching any instance). A restart has to boot
/// *that* image. The first release's recorded image is made unbootable
/// here (a checksum node-agent will refuse), so booting it instead would
/// fail the restart outright.
pub fn a_restart_boots_the_release_the_instance_was_upgraded_to_test() {
  use db <- with_db()
  let deps = test_deps(db)

  let app = fixtures.application(db)
  let region = fixtures.region(db)
  let _node = healthy_node(db, region, "deploy-restart@node")
  let first_release = built_release_with_artifact(db, app, deps.storage)
  let upgraded_release = built_release_with_artifact(db, app, deps.storage)
  let resources =
    placement.ResourceRequirements(cpu_millicores: 100, memory_mb: 64)

  let assert Ok(outcome) =
    deploy.deploy_cold(deps, app.id, region.id, first_release.id, 1, resources)
  let assert [instance] = outcome.instances
  // A cold deploy records the image it built for its release.
  let assert Ok(Some(first_image)) = release_images.get(db, first_release.id)
  assert first_image.rootfs_sha256 == dummy_image_sha256

  // What a permanent hot upgrade leaves behind.
  let assert Ok(_) =
    release_images.record(
      db,
      upgraded_release.id,
      dummy_image_source,
      dummy_image_sha256,
    )
  let assert Ok(_) =
    instances.update_release(db, instance.id, upgraded_release.id)
  let assert Ok(_) =
    release_images.record(
      db,
      first_release.id,
      dummy_image_source,
      unbootable_sha256,
    )

  // The VM goes down.
  stop_test_vm(instance)
  wait_for_vm_status(instance, node_agent_client.Stopped, 50)
  let assert Ok(_) = instances.update_status(db, instance.id, instances.Stopped)

  let assert Ok(restarted) =
    deploy.restart_instance(deps, instance.id, resources)
  assert restarted.rootfs
    == rootfs_image.ImageRef(dummy_image_source, dummy_image_sha256)
  assert restarted.instance.release_id == upgraded_release.id
  assert restarted.instance.status == instances.Running
  // Same VM id, running again on node-agent's side.
  let assert Ok(node_agent_client.Running) =
    node_agent_client.get_vm_status(
      test_node_agent_client(),
      ids.instance_id_to_string(instance.id),
    )

  stop_test_vm(instance)
}

pub fn a_running_instance_is_not_restarted_test() {
  use db <- with_db()
  let deps = test_deps(db)

  let app = fixtures.application(db)
  let region = fixtures.region(db)
  let _node = healthy_node(db, region, "deploy-no-restart@node")
  let release = built_release_with_artifact(db, app, deps.storage)
  let resources =
    placement.ResourceRequirements(cpu_millicores: 100, memory_mb: 64)
  let assert Ok(outcome) =
    deploy.deploy_cold(deps, app.id, region.id, release.id, 1, resources)
  let assert [instance] = outcome.instances

  assert deploy.restart_instance(deps, instance.id, resources)
    == Error(deploy.InstanceNotRestartable(instances.Running))

  stop_test_vm(instance)
}

/// `fixtures.release` (used by the pure-persistence tests) writes a
/// placeholder `artifact_ref` that was never actually uploaded
/// anywhere - fine for a test that only needs a valid foreign key, not
/// for this file: `deploy_cold` really downloads the artifact. This
/// builds a tiny (but real) tarball, uploads it to the same Garage
/// bucket a real build would, and points a `Built` release at it.
fn built_release_with_artifact(
  db: pog.Connection,
  app: Application,
  storage: artifact_storage.StorageConfig,
) -> releases.Release {
  let staging_dir = "/tmp/gooey-deploy-test-release-" <> uuid.v4_string()
  let assert Ok(Nil) = simplifile.create_directory_all(staging_dir)
  // Shaped like a real `gleam export erlang-shipment` entrypoint.sh
  // (see control-plane/build/erlang-shipment/entrypoint.sh) - just
  // enough that `hot_upgrade.stage_guest_agent`'s own `-eval` patch
  // (called by every `deploy_cold`, not just hot-upgrade ones) has a
  // real line to find, matching what a real deploy actually hands it.
  let assert Ok(Nil) =
    simplifile.write(
      staging_dir <> "/entrypoint.sh",
      "#!/bin/sh\nset -eu\nBASE=$(dirname \"$0\")\nexec erl -pa \"$BASE\"/*/ebin -eval \"testapp@@main:run(testapp)\" -noshell -extra \"$@\"\n",
    )

  let tarball_path = staging_dir <> ".tar.gz"
  let assert Ok(Nil) = tar_ffi.create_gzip(staging_dir, tarball_path)
  let assert Ok(Nil) = simplifile.delete(staging_dir)

  let key = "test-releases/" <> uuid.v4_string() <> ".tar.gz"
  let assert Ok(Nil) =
    artifact_storage.upload(storage, local_path: tarball_path, key:)
  let assert Ok(Nil) = simplifile.delete(tarball_path)

  let assert Ok(release) =
    releases.create(db, app.id, key, releases.Cold, uuid.v4())
  let assert Ok(built) = releases.update_status(db, release.id, releases.Built)
  built
}

/// `nodes.create`'s own column default is `unreachable` (a node isn't
/// trusted with a deploy until something's actually confirmed it's
/// up) - `sync_scheduler_capacity` deliberately only feeds `Healthy`
/// nodes into the scheduler's capacity view (see `deploy.gleam`'s own
/// doc comment on that function), so every fixture node a deploy test
/// needs to actually place onto has to be marked healthy explicitly,
/// the same way a real node's heartbeat would.
fn healthy_node(
  db: pog.Connection,
  region: Region,
  erlang_node_name: String,
) -> nodes.Node {
  let node = fixtures.node(db, region, erlang_node_name, "cookie")
  let assert Ok(node) = nodes.update_health(db, node.id, nodes.Healthy)
  node
}

fn stop_test_vm(instance: instances.Instance) -> Nil {
  let client = test_node_agent_client()
  let vm_id = ids.instance_id_to_string(instance.id)
  let _ = node_agent_client.stop_vm(client, vm_id, force: True)
  Nil
}

/// Polls node-agent until `instance`'s VM reports `status` - a stop is
/// asynchronous (the process exits, then node-agent records it).
fn wait_for_vm_status(
  instance: instances.Instance,
  status: node_agent_client.VmStatus,
  attempts_left: Int,
) -> Nil {
  let vm_id = ids.instance_id_to_string(instance.id)
  case node_agent_client.get_vm_status(test_node_agent_client(), vm_id) {
    Ok(current) if current == status -> Nil
    _ if attempts_left > 0 -> {
      process.sleep(50)
      wait_for_vm_status(instance, status, attempts_left - 1)
    }
    other ->
      panic as {
        "VM never reached the expected status: " <> string.inspect(other)
      }
  }
}

const unbootable_sha256 = "0000000000000000000000000000000000000000000000000000000000000000"

const dummy_image_source = "file:///var/lib/gooey/test-images/dummy"

const dummy_image_sha256 = "3372dfafea725a50230eb45cb07f759b9826b9762040d97e11e8063a9ba4a4e2"

/// Writes the same fixed bytes the node-agent test container already
/// has staged at `dummy_image_source`/`dummy_image_sha256` - see this
/// module's own doc comment on why a real rootfs build doesn't run
/// here.
fn fake_build_rootfs(
  _release_dir: String,
  out_path: String,
) -> Result(Nil, rootfs_builder.BuildError) {
  case simplifile.write_bits(out_path, <<"gooey-test-image":utf8>>) {
    Ok(Nil) -> Ok(Nil)
    Error(_) -> Error(rootfs_builder.OutputMissing(out_path))
  }
}

fn test_deps(db: pog.Connection) -> deploy.Deps {
  let assert Ok(started) = scheduling.start()
  deploy.Deps(
    db:,
    storage: test_storage_config(),
    scheduler: started.data,
    platform_images: test_platform_images(),
    build_rootfs: fake_build_rootfs,
    rootfs_image_url: fn(_storage, _key) { dummy_image_source },
    node_agent_client: fn(_node) { test_node_agent_client() },
    health_check_max_attempts: 10,
    health_check_initial_delay_ms: 50,
    guest_agent_source: "priv/guest_agent/gooey_upgrade_agent.erl",
  )
}

/// Points at the same node-agent test container
/// `deploy/node_agent_client_test.gleam` uses - see this module's own
/// doc comment on why `Deps.node_agent_client` has to be overridden at
/// all (a node fixture's real WireGuard overlay address isn't
/// reachable from here).
fn test_node_agent_client() -> node_agent_client.Client {
  let host = envoy.get("NODE_AGENT_TEST_HOST") |> result.unwrap("127.0.0.1")
  let port =
    envoy.get("NODE_AGENT_TEST_PORT")
    |> result.try(int.parse)
    |> result.unwrap(17_777)
  node_agent_client.client(host, port)
}

fn test_storage_config() -> artifact_storage.StorageConfig {
  let assert Ok(config) = artifact_storage.config_from_env()
    as "GOOEY_STORAGE_* env vars not set - see scripts/init-garage.sh and the root README"
  config
}

fn test_platform_images() -> deploy.PlatformImages {
  deploy.PlatformImages(
    kernel_source: dummy_image_source,
    kernel_sha256: dummy_image_sha256,
    erts_source: dummy_image_source,
    erts_sha256: dummy_image_sha256,
  )
}
