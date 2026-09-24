# Standard (cold) deploy flow

Wires together artifact retrieval, node-agent provisioning, health-check
gating, and cutover into one working pipeline: `control_plane/deploy.gleam`'s
`deploy_cold` function. "Cold" means no live-code-swap - a brand-new microVM
boots the target release, and traffic only moves to it once it's confirmed
healthy; the separate, backlogged hot-upgrade path pushes code into an
already-running BEAM process instead.

## Where the task brief's own assumptions didn't match reality

This task's brief assumed two things about its "Done" dependencies that
turned out not to hold, found by reading their actual code/docs rather than
assumed:

- **"Call into the node agent via the distributed Erlang link"** - there is
  no such link to node-agent. `node-agent/docs/design.md` §1a says outright
  that node-agent stays plain Rust and talks HTTP, specifically because a
  non-BEAM process can't join distributed Erlang - `clustering.gleam`'s own
  connectivity is to something else entirely (registered `Node`s'
  `erlang_node_name`s), with no bearing on how this reaches node-agent. That
  same design doc says, verbatim: "Building the control-plane side that
  calls this is explicitly out of scope [of the node-agent task] ... wiring
  a real caller to it is the scheduler task's job." This task is that
  caller - see `deploy/node_agent_client.gleam`.
- **The rootfs node-agent boots is a shared, generic image** - it isn't.
  `image-pipeline/init/src/main.rs` execs `/release/entrypoint.sh` directly,
  baked into the rootfs at image-build time by
  `image-pipeline/rootfs/build-rootfs.sh`. The rootfs is per-*release*, not
  a static reference like the kernel/erts images - see
  `deploy/rootfs_builder.gleam`.

## Pipeline

`deploy.deploy_cold(deps, app_id, region_id, release_id, replica_count,
resources)`, in order:

1. **Fetch the built release** (`persistence/releases.get_by_id`) - refuses
   anything not `Built` (`ReleaseNotBuilt`).
2. **Resync the scheduler's capacity view** (`deploy.sync_scheduler_capacity`)
   from `persistence/nodes.list_all` + `persistence/instances.
   count_active_by_node` - the explicit re-validation the task brief's own
   "stale capacity" risk calls for, run fresh before every deploy attempt
   rather than trusting whatever the scheduler actor last saw. Only
   `Healthy`, non-decommissioned nodes are fed in.
3. **Request placement** (`scheduling.request_placement`) - the deploy
   scheduler/placement engine task's own actor, called here for the first
   time end to end (the task brief's own risk callout: "this may be the
   first time bugs in that component surface"). A successful decision is
   reserved against the scheduler's own capacity view immediately.
4. **Fetch and extract the release artifact** (`artifact_storage.download` +
   `tar_ffi.extract`) - the same erlang-shipment tarball
   `build/orchestrate.gleam` already produces and uploads.
5. **Build and upload a rootfs image** for this specific release
   (`deploy/rootfs_builder.gleam`, `artifact_storage.upload`) - see that
   module's own doc comment for why this is injectable and what actually
   ran in this repo's own dev/CI sandbox vs. what's a documented gap.
6. **Upsert the `Placement`** (`persistence/placements.upsert`) - creates it
   on a brand-new app+region, or updates `desired_release_id`/
   `desired_replica_count` in place on a redeploy (`docs/data-model.md`
   §1a: "set `Placement.desired_release_id`", never a second row for the
   same app+region).
7. **Provision each chosen node** (`persistence/instances.create` at
   `Starting`, then `deploy/node_agent_client.start_vm`) - node-agent's own
   `POST /vms` is synchronous up through Firecracker's `InstanceStart`, so a
   `201` means the whole launch sequence already succeeded, not just "request
   accepted."
8. **Health-check gate** (`wait_for_healthy`, polling node-agent's own
   `GET /vms/:id`) - see "Health-check gating" below for what this signal
   actually is and its real limits.
9. **Cut over**: any instance that was `Running` under this `Placement`
   *before* this deploy moves to `Draining`. See "Cutover and rollback"
   below.

**Any failure after step 3 releases the placement reservation and never
touches an existing `Running` instance** - `deploy_cold`'s own top-level
error handling wraps every post-placement step, not each step handling it
individually.

## Health-check gating

Polls node-agent's `GET /vms/:id` with capped-exponential backoff (a
timeout-budget policy the caller chooses via `Deps.health_check_max_attempts`/
`health_check_initial_delay_ms`, not a hardcoded constant - a test uses a
tight budget, a real deploy a generous one, same code path either way).
`Running` succeeds; `Crashed`/`Stopped` fail immediately (retrying a status
that means the VM isn't coming back wastes the whole budget); anything else
keeps polling until the budget runs out.

**This is not the deep, app-level HTTP/TCP probe the task brief originally
suggested** ("the BEAM app exposes a readiness signal... or a TCP/HTTP probe
over the WireGuard mesh") - that isn't reachable *at all* from the control
plane yet. `node-agent/docs/design.md` §4 documents a real, concrete gap: a
node's WireGuard peer entry only covers that node's own overlay IP, not its
whole VM `/24` range, so even a fully-booted VM isn't routable from the
control plane (or from another node) over the mesh today. Node-agent's own
process-exit monitoring is the best signal available until that gap closes -
a real limitation, not a design preference, and worth revisiting once the
WireGuard mesh task's own follow-up fixes `AllowedIPs`.

## Cutover and rollback

- **Cutover** = the data model's own state, nothing more: the new
  instance(s) reach `Running`, and whatever was `Running` under the same
  `Placement` before this deploy moves to `Draining`. No edge proxy exists
  yet to hand traffic to - a future one is meant to read exactly this
  `instances.status` state rather than this module owning any routing/proxy
  logic of its own.
- **`Draining` instances are not stopped here.** The task brief's own
  gotcha calls for a hook, not a hardcoded "kill immediately" - the later
  connection-draining task needs a real grace-period window to exist at
  all, and hardcoding immediate deprovisioning now would foreclose that.
  Sweeping `Draining` instances to actually stop them is that later task's
  job.
- **Rollback on failure** (a placement, artifact, rootfs, or provisioning
  failure - anything after step 3) releases the scheduler reservation and,
  for any node this specific attempt already provisioned before hitting the
  failure, force-stops its VM and marks its `Instance` `Failed` - see
  `rollback_started`. An existing `Running` instance from a *previous*,
  successful deploy is never touched by a failed one.

## What populates the scheduler's capacity view, and its real limits

`sync_scheduler_capacity` is this task's own answer to the scheduler task's
deliberately-left-open integration seam (see `docs/deploy-scheduling.md`):
`Node.cpu_millicores`/`memory_mb` for total/available capacity,
`instances.count_active_by_node` for `current_vm_count`, and a flat,
configurable `default_max_vms_per_node` (no real per-node VM-count policy
exists anywhere yet - node-agent's own docs say so explicitly).

**Known, documented limitation**: `available_cpu_millicores`/
`available_memory_mb` are always reset to each node's *full* static
capacity on every resync - `Instance` rows don't record what resources they
were originally granted (no such column exists), so this resync can only
correctly recover a node's *VM-count* state from persistence, not its
CPU/memory reservations. Within one running scheduler-actor lifetime this
doesn't matter (the actor's own reserve-on-success, from the scheduler
task, already tracks CPU/memory correctly in memory); it only under-
protects immediately after a control-plane restart, before real deploys
have happened again. A real fix needs either a resource-requirements
column on `Instance` or full per-node metrics collection (explicitly a
separate, possibly-not-yet-built task) - flagged rather than silently
accepted.

## Recorded images and restarting an instance

The rootfs image a deploy builds is recorded against its release
(`release_images`, via `deploy/rootfs_image.gleam`). A cold deploy still
builds its release's image on every deploy and records it; a hot deploy
(`hot_upgrade.deploy_hot`) builds and records the image of the release it
upgrades *to*, before touching any instance.

`deploy.restart_instance(deps, instance_id, resources)` boots a `Stopped`
or `Failed` instance again in place - same node, same VM id - on the
release the instance is on *now*, from that release's recorded image
(built once from the release's artifact if it has none yet). Together
with `deploy_hot` moving `Instance.release_id` only on a permanent upgrade
and advancing `Placement.desired_release_id` once every running instance
is upgraded, this is what stops a restart from undoing a hot upgrade: a
VM's root disk is ephemeral (node-agent boots a fresh copy of the image),
so the upgraded code has to come from the upgraded release's own image.

Not built: deciding *when* to restart (a crash-recovery policy) - nothing
calls `restart_instance` automatically yet - and recording the resources
an instance was started with (`restart_instance` takes them as an
argument for the same reason as the capacity limitation above).

## The rootfs image URL: a real, flagged infra assumption

`rootfs_image.build_and_record` uploads the per-release rootfs to the same Garage
bucket `build/artifact_storage.gleam` already uses, then constructs the URL
node-agent fetches it from as a path-style URL against that same endpoint
(`Deps.rootfs_image_url`, defaulting to `default_rootfs_image_url`). This
only works if the bucket allows anonymous GET - node-agent's own
`image_cache.rs` fetcher (read directly, not assumed) is a bare `http://`
GET with no auth/signing support at all. A production deployment needs
either a public bucket policy for this prefix or node-agent's fetcher
extended to support signed requests - a real, separate infra decision, not
made here. `Deps.rootfs_image_url` is overridable precisely so a caller (or
a future task) can supply a different scheme without touching this
module's own orchestration logic.

## Verification

Three real, no-mock layers:

- **`test/control_plane/persistence/placements_test.gleam` /
  `instances_test.gleam`** - typed CRUD against real Postgres for the
  `placements`/`instances` tables (they've existed since the initial
  migration; this task is their first Gleam caller).
- **`test/control_plane/deploy/node_agent_client_test.gleam`** - the HTTP
  client against a *real* node-agent binary. `firecracker`/KVM itself needs
  hardware this sandbox doesn't have, so the container this talks to
  (`node-agent/test-harness/` - a committed Dockerfile and Python
  stand-in, see that Dockerfile's own comment for usage) runs the real
  node-agent against a small stand-in
  for Firecracker's own API (the same "reply 204 to everything on the
  Unix-domain `--api-sock` socket" technique the node-agent task's own §5b
  verification used, written down and kept rather than thrown away after
  one manual run) - exercising every real HTTP call/response/error path
  short of the actual firecracker/KVM boundary.
- **`test/control_plane/deploy_test.gleam`** - the end-to-end smoke test
  the task brief asks for: a fresh cold deploy provisions a real node-agent
  VM, health-checks it, and confirms `Running` on both sides (this app's
  own bookkeeping and node-agent's own status endpoint); a second deploy of
  a new release drains the first instance; a placement failure and a
  provisioning failure each leave a prior successful deploy untouched and
  roll back what they themselves started. Deliberately scoped as a smoke
  test, not a comprehensive suite - the task brief explicitly calls out a
  separate, later backlog task for that, and this file says so in its own
  doc comment rather than trying to be that suite.

**Two pieces couldn't run for real in this sandbox, documented rather than
silently faked**: an actual `firecracker`/KVM boot (no `/dev/kvm` here,
same constraint the node-agent task itself hit), and building a real
per-release rootfs image (needs a statically-linked `busybox` and a
vendored Erlang/OTP build this environment hasn't produced - see
`deploy/rootfs_builder.gleam`'s own doc comment). Both are real,
named gaps to close before relying on this in production, not gaps this
task's own verification pretends don't exist.

## Where things live

- `src/control_plane/deploy.gleam` - the pipeline itself (`deploy_cold`).
- `src/control_plane/deploy/node_agent_client.gleam` - the HTTP client to
  node-agent's own API.
- `src/control_plane/deploy/rootfs_builder.gleam` - the injectable
  per-release rootfs build step.
- `src/control_plane/persistence/placements.gleam` /
  `instances.gleam` - typed CRUD for the `Placement`/`Instance` tables.
