# Node agent: Firecracker microVM lifecycle management

Status: **implemented and verified as far as this sandbox allows** - no
`/dev/kvm` here (see §5), so a real microVM never actually boots in this
environment. Everything up to and including driving a
firecracker-API-shaped process through its full lifecycle over the
agent's real HTTP surface was verified against a stand-in for the
`firecracker` binary (§5).

## 1. Decisions made now, per the task brief

### 1a. Language: stays Rust; talks to the control plane over HTTP, not distributed Erlang

The task brief's own suggested design assumes this agent is a BEAM node
joining distributed Erlang directly with the control plane. But
`node-agent/` was already scaffolded as a Rust crate (the mono-repo
task's explicit choice), and switching it to Gleam/OTP now would reverse
that decision for the one component where Rust's systems-programming fit
(process control, raw sockets, `ip`/tap device management) is clearest.

**Consequence**: this agent doesn't get OTP supervision trees or
distributed-Erlang message passing for free. §2 describes what replaces
each:

- OTP supervision -> a `Launcher` trait + a registry (`vm_manager.rs`)
  built on plain Rust concurrency primitives (threads, channels, a
  mutex-guarded map) - the `simple_one_for_one` shape the task brief asks
  for, without OTP underneath it.
- Distributed Erlang to the control plane -> this agent exposes its own
  local HTTP API (`api.rs`): `POST /vms`, `DELETE /vms/:id`, `GET /vms`,
  `GET /vms/:id`, `GET /healthz`. **Building the control-plane side that
  calls this is explicitly out of scope** - "Build deploy scheduler and
  placement engine" depends on this task, not the reverse, and
  `control_plane/api.gleam` is still a placeholder. This task's
  deliverable is the agent's side of that interface, working and tested;
  wiring a real caller to it is the scheduler task's job.

### 1b. No Jailer

Firecracker's Jailer provides process isolation (chroot, cgroups) beyond
what a bare `firecracker --api-sock ...` process gets. Skipped for this
MVP, exactly as the task brief allows ("flag this as a decision, not
necessarily in scope"). **This is real tech debt**, not a shrug: this
agent will eventually run untrusted tenant code, and a compromised guest
escaping to the bare Firecracker process (rather than a jailed one) has a
larger blast radius. Worth a line item in "Perform security review of
remote shell and auth subsystems" or a dedicated follow-up before this
carries real tenant workloads.

### 1c. Capacity limits: a hook, not a policy

`VmConfig` carries `vcpu_count`/`mem_size_mib` per VM, and nothing in
this agent currently rejects a `start_vm` call that would oversubscribe
the host - there's no scheduler yet to make that call meaningful. The
hook this leaves for that task: `VmManager::list()` already returns
every VM's config-implied resource footprint if a future capacity check
wants to sum it before calling `start_vm` at all, and `start_vm` itself
is the natural place to add a hard rejection once there's a policy for
what "full" means. Not designing that policy now, per the task brief.

### 1d. Every VM boots its own copy of the rootfs

The rootfs is attached read-write - it is the guest's root filesystem,
and the hot-upgrade guest agent writes its `releases/`, `versions/` and
`current-lib/` under `/release`. Attaching `ImageCache`'s cached file
itself (as this agent originally did) meant guest writes changed the
bytes cached under a sha256 that no longer matched them, and two VMs from
the same image mounted one ext4 file read-write at once. So `launch`
copies the cached rootfs to `<runtime_dir>/<vm_id>.rootfs.ext4`
(`vm_rootfs.rs`), attaches that, and `cleanup` deletes it; cached images
are stored read-only (0444) so nothing can alter them again. The erts
drive stays shared and read-only.

- **How it copies**: a reflink (`FICLONE`) first - constant time, blocks
  only duplicated when the guest writes them - on filesystems that
  support it (btrfs, XFS with reflink) when the runtime dir and image
  cache are on the same filesystem; otherwise an in-kernel
  `copy_file_range` copy.
- **Cost**: a real image-pipeline rootfs is 20 MiB (init, busybox, glibc
  closure, one release; the ~50 MiB runtime lives on the erts drive).
  Measured with the real `rootfs.ext4`, 21 copies each (WSL2, page cache
  warm, as it is right after `ensure_cached`): median 24 ms on ext4 (max
  202 ms when writeback kicked in), 12 ms on tmpfs. Reflink wasn't
  measured (no reflink filesystem available); it doesn't depend on image
  size. Disk: one rootfs-sized file per running VM, freed on stop.
- **Boot time**: unaffected by definition - image-pipeline's <300ms
  target (`verify/boot-time-test.sh`) is measured from `InstanceStart`
  to init's first console line, and the copy happens before Firecracker
  is even spawned. It adds to `POST /vms` latency instead.
- **Consequence**: a VM's root disk is ephemeral. Whatever the guest
  wrote is gone once it stops, and a restart boots the pristine image -
  including a release that was hot-upgraded while it ran, which comes
  back on the release baked into its image.
- **Pre-existing caches**: images cached by an older node-agent may
  already have been written to by a guest. They're made read-only on
  their next use but not re-hashed (that would cost a full sha256 of
  every image on every start); clear the image cache directory once
  after upgrading node-agent.

### 1e. Runtime instrumentation (:observer/:recon-style) is not collected here

A task asked for this agent to sample the BEAM's supervision tree, process
list, memory, reductions and mailbox lengths. This agent is not a BEAM node
(§1a); the BEAM nodes are the tenant releases inside the VMs. So the sampler
runs *there* (`control-plane/priv/guest_agent/gooey_observe*.erl`, started next
to the hot-upgrade guest agent) and this agent only relays what it holds:
`GET /vms/:id/observe?since=<seq>&max=<n>&boot=<ms>` reads the guest's bounded
snapshot buffer by cursor, `GET /vms/:id/observe/sample` takes a fresh
snapshot (`observe.rs`). The control plane polls it. Design, schema, overhead
and verification: `control-plane/docs/node-observability.md`.

## 2. Architecture

```
api.rs           <- HTTP server: POST/DELETE/GET /vms, GET /healthz
  |
vm_manager.rs     <- registry: start/stop/status, exit-event bookkeeping
  |
  |-- Launcher trait -----------------------------------------------
  |                                                                  |
  FirecrackerLauncher (real)                          FakeLauncher (tests)
  |
  |-- image_cache.rs   fetch/verify/cache kernel+rootfs+erts by sha256
  |-- vm_rootfs.rs     per-VM writable copy of the cached rootfs
  |-- network.rs        create/delete tap device, VM addressing
  |-- process.rs         spawn firecracker, monitor for exit
  |-- firecracker.rs      the UDS API client (boot-source, drives, ...)
        |
        http.rs   <- shared minimal HTTP/1.1 read/write, no deps
```

Each module has a focused doc comment explaining its own contract and
tradeoffs; this document is the cross-cutting view.

**Why a `Launcher` trait**: `vm_manager.rs`'s own job - registry state,
status transitions on start/stop/crash - is testable without any of
`firecracker`, `/dev/kvm`, or root. Production wiring
(`FirecrackerLauncher`) does the real sequence; tests inject a
`FakeLauncher` that spawns `sleep`/`false` in place of `firecracker`,
matching the same "inject the boundary that needs an unavailable
resource" pattern used for `node_connector.ConnectFn` in the clustering
task.

**Why hand-rolled HTTP** (`http.rs`), not a crate: every API this agent
speaks - Firecracker's, and its own - is small, synchronous, and always
sends a `Content-Length` body. No chunked encoding, no keep-alive, no
async runtime needed. Kept dependency-light on purpose for an
infrastructure agent: `serde`/`serde_json` (JSON), `sha2` (checksums),
`libc` (`kill(2)`, and the tap and `FICLONE` ioctls) are the only three real
dependencies.

## 3. VM lifecycle, in order (`FirecrackerLauncher::launch`)

1. `image_cache::ensure_cached` for the kernel, rootfs, and erts drive -
   fetch (if not already cached) and verify the sha256, refusing to
   proceed on a mismatch. The erts drive (the shared Erlang/OTP runtime
   - see `image-pipeline/rootfs/build-erts-drive.sh`) has the same
   source/checksum for every deployed app, so this step only ever
   fetches it once per node - every later `start_vm` call for a
   different app on the same node hits the cache (§image_cache.rs's own
   sha256 content-addressing already gives this for free, no special
   case needed).
2. `vm_rootfs::prepare` - copy the cached rootfs to this VM's own
   `<runtime_dir>/<vm_id>.rootfs.ext4` (§1d).
3. `network::create_tap` - create the VM's tap device, bring it up,
   assign its host-side address (§4).
4. `process::spawn_and_monitor` - spawn `firecracker --api-sock <path>
   --id <vm_id>`, with a dedicated thread watching for its exit however
   it happens (natural, crash, or a signal from `stop_vm`).
5. `firecracker::Client::wait_until_ready` - poll for the API socket with
   backoff (5ms up to 200ms) rather than a fixed sleep, since Firecracker
   can die between "process launched" and "socket bound" - exactly the
   race the task brief calls out.
6. Configure: `set_boot_source`, `set_drive` (this VM's own rootfs copy,
   read-write) *then*
   `set_drive` (erts, read-only) - registered second, deliberately: the
   kernel enumerates virtio-blk devices in Firecracker API registration
   order, and `image-pipeline/init/src/main.rs` depends on the erts
   drive landing at a fixed, predictable `/dev/vdb` rather than
   discovering it at runtime - `set_machine_config`,
   `set_network_interface`.
7. `start_instance` (`InstanceStart`).

Any failure at steps 1-7 unwinds what already succeeded (kills the
process if it was spawned, deletes the tap device and the rootfs copy)
before returning an
error - `start_vm` never leaves a half-started VM registered. Verified
for real, not just by inspection: see §5's checksum-mismatch and
socket-never-ready runs.

**Restarting a VM id**: `start_vm` for an id whose VM has already
`Stopped` or `Crashed` replaces that record - control-plane restarts a
crashed instance under its own id (`deploy.restart_instance`). An id that
is still starting, running or stopping is rejected (`409`). The exit
handler runs the launcher's `cleanup` *before* it publishes the
Stopped/Crashed status, so a restart can never race the previous VM's
cleanup into deleting the new VM's tap device.

## 4. VM addressing

Each node owns `172.16.<node_slot>.0/24` for its own VMs, `node_slot` a
deterministic hash of the node's own id. Deliberately a **separate**
range from the WireGuard host-overlay addresses
(`10.100.0.0/16`, see `control-plane/docs/wireguard-mesh.md`), not a
subdivision of it - that /16 only has two free octets, not enough to
encode region, node, *and* per-VM addressing at once. Within a node's
/24, each VM gets a point-to-point /30 (host side + guest side),
selected by a hash of the VM's own id - up to 64 VMs per node. Both
hashes are pure functions of an id (see `network::tap_addresses`), not
tracked allocation state - the same philosophy as the WireGuard
overlay-IP assignment.

**Known gap, called out rather than silently left**: for a VM to be
reachable *from another node* over the mesh, that node's WireGuard peer
entry for this node needs `AllowedIPs` extended to include this node's
whole `/24` VM range, not just its single host overlay IP.
`wireguard/reconcile.sh` doesn't do that yet - it would need to compute
this same `node_slot` for every peer, which needs either a shared
implementation between the bash prototype and this Rust code, or a
registry column. This is why the task's "confirm the VM is reachable
from another mesh node" verification step couldn't be completed even
setting aside the `/dev/kvm` problem - the routing isn't wired up yet.
Left as a concrete, specific follow-up, not a vague TODO.

## 5. Verification

No `/dev/kvm` in this sandbox (WSL2 doesn't expose nested virtualization
by default) and no `firecracker` binary - a real microVM boot, and the
"reachable over the WireGuard mesh" check that depends on it, could not
be run here. What was actually verified, for real:

### 5a. Unit/integration tests (40, all passing, `cargo test`)

- `http.rs`: request/response round-trips.
- `firecracker.rs`: every API call's request shape, against a real
  `UnixListener`-backed fake server (stdlib only, no firecracker needed)
  - boot-source, drive, machine-config, network-interface, start action,
    plus a rejected-request and a socket-never-ready case.
- `process.rs`: real process spawn/monitor using `true`/`false`/`sleep`
  as stand-ins - natural exit (success and failure), `terminate`
  (SIGTERM), and `kill` (SIGKILL) all correctly detected by the monitor
  thread.
- `image_cache.rs`: real file-based and real-HTTP-over-a-real-TCP-socket
  fetch, checksum verification (including a deliberately corrupted
  case), and cache-hit avoiding a refetch.
- `network.rs`: the addressing scheme's determinism, uniqueness across
  VMs/nodes, and that deleting a nonexistent tap device isn't an error.
- `vm_manager.rs`: start/stop/status/list/crash-detection bookkeeping
  against `FakeLauncher`.
- `api.rs`: the full HTTP surface end-to-end over a real `TcpListener`.

### 5b. Real end-to-end run, against a stand-in for `firecracker`

Since real `firecracker` needs `/dev/kvm`, this used a ~30-line Python
script that opens the `--api-sock` Unix socket and replies `204` to every
request (a stand-in for Firecracker's API, not for the hypervisor itself
- see the task's own framing of "verify what's verifiable"). Run in a
Docker container with `--cap-add=NET_ADMIN --device /dev/net/tun` (the
real compiled `node-agent` binary, built for the `x86_64-unknown-linux-musl`
target so it would run regardless of the container's libc):

- **`POST /vms` with a deliberately wrong checksum**: rejected with
  `"checksum mismatch: ... refusing to use a corrupted/tampered image"` -
  no VM registered.
- **`POST /vms` with the firecracker binary replaced by `sleep`** (which
  rejects `--api-sock`-shaped args and exits immediately): failed with
  `"firecracker's API socket never became ready"` - the readiness-timeout
  path, not a hang. The registry entry was removed on this failure (`GET
  /vms/<id>` afterwards: `"no such VM"`).
- **`POST /vms` against the real fake-firecracker stand-in**: succeeded -
  `{"id":"vm-real-4","status":"running"}`. A real tap device
  (`tapvmreal4`) existed on the host while it ran, confirmed via `ip link
  show`.
- **`DELETE /vms/vm-real-4`**: `204`, status became `"stopped"`, and the
  tap device was gone afterwards - `ip link show` showed nothing.
- **External crash detection**: started another VM, then `kill -9`'d the
  fake-firecracker process directly (not through this agent's own stop
  path). `GET /vms/vm-crash-test` then reported
  `"crashed: process exited unexpectedly (code None)"` - and the tap
  device was already gone, cleaned up automatically by the same exit-event
  handling that updates status, with no further action needed.

This exercises the entire lifecycle - image verification, tap
create/delete, process spawn/monitor, the real Firecracker API request
sequence, graceful stop, and external-crash detection with cleanup -
against everything except the actual `firecracker`/KVM boundary itself.

### 5c. Not verified here, and why

- **Booting a real OTP release inside a real microVM, reachable over the
  WireGuard mesh** - needs `/dev/kvm` (not present) and a real kernel/
  rootfs pair (the "Build minimal rootfs/kernel image pipeline for BEAM
  releases" task is Backlog, exactly the risk the task brief flagged).
  Also blocked on §4's `AllowedIPs` gap even if a VM did boot. Before
  relying on this agent in production, run it against real KVM hardware
  with a real Firecracker binary and a real image pair.
- **A startup reconciliation sweep for orphaned state** (the task
  brief's own gotcha: "if the agent itself crashes mid-VM-lifecycle, you
  can leak tap devices, sockets, and orphaned Firecracker processes").
  **Not built.** This agent cleans up correctly when *it* detects an exit
  event during its own run (§5b's crash-detection case), but has no
  logic to scan for and adopt-or-clean state left behind by a *previous*
  agent process that crashed before this one started. Concrete gap, not
  a vague one: `network::delete_tap` is already idempotent and safe to
  call speculatively - a sweep would need to enumerate `runtime_dir` for
  socket files and tap devices matching this agent's naming convention
  and reconcile each against `VmManager`'s (empty, on a fresh start)
  registry.
