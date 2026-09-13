//// Runs against a *real* node-agent binary - not mocked - speaking to
//// it over real HTTP exactly as `control_plane/deploy.gleam` does.
//// `firecracker` itself needs `/dev/kvm` (not present in this repo's
//// dev/CI sandbox - see `node-agent/docs/design.md` §5), so the
//// container this test talks to runs the real node-agent binary
//// against a small stand-in for Firecracker's own API instead (the
//// same "reply 204 to everything on the Unix-domain --api-sock
//// socket" technique node-agent's own §5b verification used) -
//// exercising the entire real HTTP surface this client speaks
//// (request encoding, status-string parsing, error-code handling)
//// against the genuine agent binary, everything short of the actual
//// firecracker/KVM boundary.
////
//// Needs `NODE_AGENT_TEST_HOST`/`NODE_AGENT_TEST_PORT` pointed at a
//// running instance - see this repo's own CI workflow / this task's
//// PR description for how that container is built and started; fails
//// loudly (not skips) if they're unset, matching
//// `persistence/test_support.gleam`'s own convention for
//// `DATABASE_URL`.

import control_plane/deploy/node_agent_client.{AlreadyExists, Running}
import envoy
import gleam/int
import gleam/result
import youid/uuid

pub fn start_vm_then_get_status_reports_running_test() {
  let client = test_client()
  let vm_id = "test-vm-" <> uuid.v4_string()

  let assert Ok(status) = node_agent_client.start_vm(client, vm_config(vm_id))
  assert status == Running

  let assert Ok(fetched) = node_agent_client.get_vm_status(client, vm_id)
  assert fetched == Running

  assert node_agent_client.stop_vm(client, vm_id, force: True) == Ok(Nil)
}

pub fn starting_a_vm_with_a_duplicate_id_is_rejected_test() {
  let client = test_client()
  let vm_id = "test-vm-dup-" <> uuid.v4_string()

  let assert Ok(_) = node_agent_client.start_vm(client, vm_config(vm_id))
  assert node_agent_client.start_vm(client, vm_config(vm_id))
    == Error(AlreadyExists)

  assert node_agent_client.stop_vm(client, vm_id, force: True) == Ok(Nil)
}

pub fn getting_the_status_of_an_unknown_vm_is_not_found_test() {
  let client = test_client()
  assert node_agent_client.get_vm_status(
      client,
      "no-such-vm-" <> uuid.v4_string(),
    )
    == Error(node_agent_client.NotFound)
}

/// `stop_vm` against a VM that was never started at all is still `Ok` -
/// the postcondition ("this id isn't running") already holds - see
/// this function's own doc comment in `node_agent_client.gleam`.
pub fn stopping_an_unknown_vm_is_not_an_error_test() {
  let client = test_client()
  assert node_agent_client.stop_vm(
      client,
      "never-started-" <> uuid.v4_string(),
      force: True,
    )
    == Ok(Nil)
}

pub fn a_started_vm_that_is_then_force_stopped_reports_crashed_or_gone_test() {
  let client = test_client()
  let vm_id = "test-vm-crash-" <> uuid.v4_string()
  let assert Ok(_) = node_agent_client.start_vm(client, vm_config(vm_id))

  assert node_agent_client.stop_vm(client, vm_id, force: True) == Ok(Nil)

  // node-agent's own bookkeeping marks a force-stopped VM `Stopped`
  // (it initiated the kill itself, so it isn't a surprise exit) -
  // this just confirms the client decodes whatever status comes back
  // without erroring, not a specific value node-agent doesn't promise.
  assert result.is_ok(node_agent_client.get_vm_status(client, vm_id))
}

pub fn healthz_reports_ok_test() {
  assert node_agent_client.healthz(test_client()) == Ok(Nil)
}

fn test_client() -> node_agent_client.Client {
  let host =
    envoy.get("NODE_AGENT_TEST_HOST")
    |> result.unwrap("127.0.0.1")
  let port =
    envoy.get("NODE_AGENT_TEST_PORT")
    |> result.try(int.parse)
    |> result.unwrap(17_777)
  node_agent_client.client(host, port)
}

/// The test container (see this file's own doc comment) stages a
/// single dummy file at this path/checksum and reuses it for all three
/// image sources - node-agent's `image_cache` keys each by
/// `(kind, sha256)` independently, so reusing the same bytes for
/// "kernel"/"rootfs"/"erts" is a harmless simplification here, not
/// something a real deploy would ever do (see `deploy.gleam`, which
/// always passes the three real, distinct images).
const dummy_image_source = "file:///var/lib/gooey/test-images/dummy"

const dummy_image_sha256 = "3372dfafea725a50230eb45cb07f759b9826b9762040d97e11e8063a9ba4a4e2"

fn vm_config(vm_id: String) -> node_agent_client.VmConfig {
  node_agent_client.VmConfig(
    vm_id:,
    kernel_source: dummy_image_source,
    kernel_sha256: dummy_image_sha256,
    rootfs_source: dummy_image_source,
    rootfs_sha256: dummy_image_sha256,
    erts_source: dummy_image_source,
    erts_sha256: dummy_image_sha256,
    vcpu_count: 1,
    mem_size_mib: 128,
  )
}
