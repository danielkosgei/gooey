# Hot code upgrade deploy strategy

`control_plane/hot_upgrade.gleam` is the second deploy mode: instead of
booting a brand-new microVM (`deploy.deploy_cold`), it pushes a new
release's code into an **already-running** node and drives OTP's
`release_handler` through a real, in-place code swap - no VM restart, no
process restart for anything the appup didn't touch. It consumes
`hotupgrade.gleam`'s own `Report`/relup output (the "release-to-release
code diffing" task) exactly as that task's own docs said the next one
would, and mirrors `deploy.gleam`'s `Deps`-injection shape without reusing
it directly - a hot upgrade targets *existing* instances (no scheduler
placement, no new rootfs image, no cutover/draining), different enough in
shape that force-fitting it into the cold-deploy pipeline would cost more
clarity than it saves.

**This still isn't a magic "zero-risk" path.** `hotupgrade.gleam`'s own
bias carries all the way through here: anything the diff can't confidently
call safe is `RequiresColdDeploy`, and this module never attempts a
partial or best-effort upgrade over that refusal.

## The reachability problem, and how it's actually solved

The task brief's own suggested design assumed control-plane could reach a
node-agent-managed VM directly (originally via distributed Erlang, later
just "some RPC"). Neither is true, for the same reason `deploy/
node_agent_client.gleam`'s own doc comment already gives for cold deploys:
node-agent is a plain Rust process that never joins the BEAM cluster, and
control-plane only ever reaches it over HTTP, on the node's WireGuard
overlay address.

That's one hop short of what a hot upgrade needs, though: `release_handler`
only operates on **its own node's own code** - something has to actually
run *inside* the tenant's own BEAM VM to call `set_unpacked`/
`install_release`/`make_permanent`. Two more real constraints rule out the
obvious answers:

- The guest VM's own IP (`node-agent/src/network.rs`'s `tap_addresses`,
  `172.16.<node_slot>.0/24`) is **not** reachable over the WireGuard mesh
  today - that's the "known gap" `network.rs`'s own module doc already
  names (`AllowedIPs` would need to cover a node's whole VM range, not
  just its own host address). So control-plane can't reach the guest
  directly even with a network client of its own.
- node-agent, however, **shares a host** with every VM it starts - the
  tap device's host-side address and the guest's own address are the two
  ends of the same point-to-point `/30`, entirely local to that host, no
  mesh routing involved at all. node-agent already has a routable path to
  the guest with zero networking changes.

So the chain is **control-plane -(HTTP, existing)-> node-agent -(new, TCP
over the local tap link)-> a small agent running inside the guest's own
BEAM node**. node-agent still never joins distributed Erlang - the guest
agent speaks a tiny, dependency-free, hand-rolled protocol instead (see
below), matching node-agent's own "no deps beyond what's strictly needed"
philosophy (`node-agent/src/http.rs`'s own doc comment makes the same
tradeoff for its *inbound* API).

## `priv/guest_agent/gooey_upgrade_agent.erl`

A single, dependency-free Erlang module (`gen_tcp`, `erl_tar`,
`release_handler`, `application` - nothing else) that `hot_upgrade.gleam`
compiles with a plain `erlc` and stages into **every** deployed release's
own shipment, cold or hot (`stage_guest_agent`, called from
`deploy.gleam`'s own cold-deploy pipeline too - see below) - so a release
is always hot-upgrade-ready the moment it's running, not just the ones
that happen to go through `deploy_hot` first.

**How it rides along with zero changes to `image-pipeline`**: it's staged
at `gooey_agent/ebin/` inside the shipment - a plain top-level `<app>/ebin`
directory, exactly the shape entrypoint.sh's own `-pa "$BASE"/*/ebin` glob
(see `control-plane/build/erlang-shipment/entrypoint.sh`, gleam's own
generated dispatcher) already picks up automatically. The *only*
entrypoint.sh edit needed is prepending `gooey_upgrade_agent:start(), ` to
its `-eval` argument, so the agent starts (and returns immediately - it
just spawns a listener) before `$PACKAGE@@main:run($PACKAGE)` takes over
the same expression. `stage_guest_agent` makes this one, idempotent, text
edit directly - no image-pipeline rootfs/init/boot-flag changes at all.

It listens on a fixed TCP port (`4499`) for one request/reply, connection
closed after:

```text
-> HOTUPGRADE <release_name> <current_vsn> <new_vsn> <package_len>\n
-> <package_len bytes: a gzip tar - start.{rel,boot,script}, relup, apps/<app>-<vsn>/ebin/*>
<- OK <new_vsn>\n            (or)
<- FAILED <reason>\n
```

Deliberately not HTTP or JSON: node-agent (the only client) is plain Rust
with no reason to add a JSON dependency just for this, and every field is
already whitespace-free.

### What it actually does, per request

1. Extracts the package into `<root>/versions/<new_vsn>/`.
2. `ensure_release_handler_ready/3` - bootstraps `release_handler`'s own
   bookkeeping for the *currently running* release (see "Four real bugs"
   below for why this has to happen in a very specific order).
3. Copies `relup` and `start.boot` into `<root>/releases/<new_vsn>/`.
4. `release_handler:set_unpacked/2`, then `install_release/2` - this is
   the actual hot-swap: `code:load_binary`/`sys:change_code`, driven
   entirely by the relup's own instructions. Its own built-in
   revert-on-failed-install behaviour is what gives this the "abort and
   revert to the old release" safety net the task brief asks for - no
   extra rollback logic was written here, on purpose (the task brief's
   own gotcha: don't build the fancier automatic-rollback/retry logic
   this task doesn't own).
5. `release_handler:make_permanent/1` - so the change survives a future
   node restart.

Any exception anywhere in that sequence is caught and reported as
`FAILED <reason>` - the caller (node-agent, then control-plane) always
gets a real answer, never a hung connection.

## Four real bugs, found only by running this against a real node

Every one of these was found empirically (`beam_lib:chunks(..., 
[abstract_code])` + `erl_prettypr` to read `release_handler`'s own
decompiled source when its behaviour didn't match the docs, the same
technique `hotupgrade.gleam`'s own `beam_analysis.erl` uses on tenant
code) - not assumed, and not left as "should work" without a real fixture
proving it. `test/control_plane/hot_upgrade_agent_test.gleam` is what
caught all four, one at a time, exactly as intended.

1. **`release_handler`'s gen_server reads `sasl`'s `releases_dir` env
   once, at `sasl`'s own startup** - not from whatever arguments
   `create_RELEASES/4` happens to be called with later, and not
   re-read on demand. Starting `sasl` before a `RELEASES` file exists
   makes `release_handler` bootstrap itself against a bogus default (this
   OTP install's own version number, "29" here) that no later
   `create_RELEASES` call can undo. Fix: `ensure_release_handler_ready/3`
   writes the *current* release's `RELEASES` file **before** ever
   starting `sasl` - deferred to the first hot-upgrade request, since
   this node was never booted via `-boot` and `Name`/`CurrentVsn` aren't
   known any earlier than that.
2. **`create_RELEASES/4` and `set_unpacked/2` both unconditionally append
   `App-Vsn` to whatever directory their `AppDirs` entries give** - the
   directory they want is the *parent* of a real `App-Vsn/ebin`, not the
   app's own directory. Fine for `kernel`/`stdlib`/`sasl` (already laid
   out that way on any real OTP install) but wrong for gleam's own
   shipment layout (`<app>/ebin`, no version suffix at all). Fixed two
   different ways for the two different releases involved: the
   *currently running* one gets a one-time, conventionally-named copy of
   its real `ebin` (`current_app_dir/2` - not a symlink, since this file
   is tested on a Windows dev sandbox where an unprivileged symlink isn't
   a safe assumption, even though the real Linux deployment target would
   have been fine either way); the *new* release just gets packaged with
   the right naming to begin with (`hot_upgrade.gleam`'s own `stage_app`
   writes `apps/<app>-<vsn>/ebin`), no workaround needed there at all.
3. **`install_release/2` looks for `relup` at
   `<releases_dir>/<NewVsn>/relup`** - confirmed by reading
   `release_handler`'s own `do_get_rh_script/4`: it tries an
   upgrade-shaped read there first (`{ToVsn, UpFromList, _}`, exactly
   what `systools:make_relup` produces) and only falls back to
   `<releases_dir>/<CurrentVsn>/relup` as a *downgrade*-shaped read if
   that's missing. An early version of this file copied relup to the
   wrong (current-version) directory and hit `{bad_relup_file, _}` for
   real before landing on this fix.
4. **`install_release/2` also needs a boot script**,
   `<releases_dir>/<NewVsn>/start.boot` - something `hotupgrade.gleam`'s
   own `relup.gleam` never had a reason to produce (that task's own job
   stopped at `.appup`/`relup` generation). `hot_upgrade_ffi.erl` adds
   the one missing FFI call this needs, `systools:make_script/2`, and
   `package_upgrade` names the generated `.rel`/`.boot`/`.script`
   `start.*` specifically so they land at the fixed name
   `release_handler` expects with no rename step.

## Packaging (`hot_upgrade.gleam`'s `package_upgrade`)

Reuses `hotupgrade.diff_releases`'s own `work_dir/new` (a full copy of the
new shipment, `.appup` files already written into every changed app) and
`relup` output directly - no changes to that module were needed. Builds a
gzip tar:

```text
start.rel            <- the new release's .rel (renamed from work_dir's own)
start.boot            <- systools:make_script/2's own output
start.script
relup                 <- copied straight from hotupgrade.diff_releases's own output
apps/<app>-<vsn>/ebin/*  <- every app's full new ebin - not just the changed
                            ones, so the guest agent's own set_unpacked/2
                            AppDirs is one uniform, freshly-extracted
                            location per app, no mixing "new" and
                            "wherever the old shipment already has it"
```

## Orchestration (`hot_upgrade.deploy_hot`)

1. Fetches the target app+region's current `Placement` and the release
   it's currently pointed at, plus the new release - both must be
   `Built`.
2. Downloads and extracts both artifacts, stages the guest agent into the
   new one (`stage_guest_agent` - belt-and-suspenders; `deploy_cold`
   already does this for every release, but a hot upgrade doesn't assume
   the new release necessarily went through a cold deploy first).
3. Runs `hotupgrade.diff_releases`. `RequiresColdDeploy` short-circuits
   here with the full blocking list - the caller's job to fall back to
   `deploy.deploy_cold`, never attempted automatically by this module.
4. Packages the result, uploads it to the same object storage cold
   deploys already use (mirroring `deploy.gleam`'s own
   `build_and_upload_rootfs`/`rootfs_image_url` pattern exactly, down to
   the injectable `package_url` function for testability).
5. For every currently-`Running` instance of the app+region on the *old*
   release: records a `hot_upgrade_attempts` row (`Pending`), calls
   node-agent's `POST /vms/:id/hot-upgrade`, and updates that row to
   `Permanent`/`Failed` based on the real reply - on `Permanent`, also
   repoints `instances.release_id` at the new release (the only place
   that column is ever updated after creation; unlike a cold deploy, a
   hot upgrade keeps the *same* instance/process alive rather than
   creating a new row).

A partial failure across multiple instances is **not** rolled back - each
instance's own `hot_upgrade_attempts` history is the record of what
actually happened, and an instance that reached `Permanent` stays there
even if a later one in the same call fails. Automatic retry/rollback
across instances is explicitly the separate, still-Backlog "connection-
draining safeguards"/"automatic rollback" tasks - not built here, per the
task brief's own scope line.

## Persistence

`hot_upgrade_attempts` (migration `20260913194432`) - one row per attempt,
not one row updated in place per instance: a failed attempt followed by a
cold-deploy fallback, or a retried hot upgrade, both want their own
history rather than overwriting what happened before, the same reasoning
`releases.previous_release_id` chains already use. Status values are
`queued`/`installed`/`permanent`/`errored` on disk (not
`pending`/.../`failed`) purely to dodge a squirrel-generated Gleam name
collision with `release_status`'s own `Pending`/`Failed` constructors in
the same generated module - the exact problem migration `20260913170630`
already hit and fixed the same way for `instance_status`.
`persistence/hot_upgrade_attempts.gleam`'s own `AttemptStatus` type still
calls these `Pending`/`Failed` at the application level.

## node-agent changes

- `POST /vms/:id/hot-upgrade` (`api.rs`) - takes the same shape as
  `POST /vms`: fetch-and-verify the package via the existing
  content-addressed `ImageCache` (a new `ImageKind::HotUpgradePackage`,
  otherwise identical to how the boot-time kernel/rootfs/erts images are
  already handled), then relay it to the guest.
- `hotupgrade.rs` - the actual TCP relay: connects to the VM's guest IP
  (`VmManager::guest_ip`, a thin wrapper around
  `network::tap_addresses` - a pure function of `(node_id, vm_id)`, no
  new state to track) on the guest agent's fixed port, sends the header
  + package bytes, blocks for the one reply line.
- The hot-upgrade route always returns HTTP `200` with a
  `{"status": "permanent"|"failed", "detail": "..."}` body - the HTTP
  request itself succeeding is a separate question from whether the
  *upgrade* succeeded, the same shape `VmSummary`'s own
  `Crashed(reason)` already uses for "well-formed body describes the
  outcome" rather than mapping every non-happy-path onto an HTTP status
  code.

## What this could and couldn't verify here

**Verified for real, against a real node, not simulated**:
`test/control_plane/hot_upgrade_agent_test.gleam` compiles a real
gen_server (`counter_srv`, plain Erlang, not `gleam_otp`'s own actor - see
`hotupgrade_test.gleam`'s own doc comment for why) and a real touched
module (`helper_mod`) into two real shipment-shaped directories, boots
"the guest" as a genuinely separate OS process running the real,
unmodified `gooey_upgrade_agent.erl`, drives it through a real hot upgrade
over a real TCP connection, and confirms:

- The untouched process's **pid is bit-for-bit identical** before and
  after - proof nothing restarted it.
- Its **in-memory state survives** (a counter bumped to `2` before the
  upgrade reads back `2` after, not reset to its `init` default `0`).
- The touched module's **new code is what's actually running**
  (`helper_mod:marker()` reads `"v2"` after, `"v1"` before).

`test/control_plane/hot_upgrade_test.gleam` separately covers
`stage_guest_agent` (real compile, real entrypoint.sh patch, confirmed
idempotent) and `package_upgrade` (real tar, extracted and checked for
every expected member) directly, since the agent-verification test above
boots the guest by hand and never exercises either.
`node-agent/src/hotupgrade.rs` and the new `api.rs` route have their own
real-socket unit/integration tests (a real `TcpListener` standing in for
the guest agent, matching every other node-agent module's own testing
convention).

**Not verified here, and why** (the same "verify what's verifiable, name
what isn't" precedent as `node-agent/docs/design.md` §5c and
`deploy/rootfs_builder.gleam`'s own doc comment):

- **A real Firecracker microVM boot with the patched entrypoint.sh and
  the guest agent actually starting inside it** - no `/dev/kvm` in this
  sandbox, the same gap that's blocked real-VM verification for every
  node-agent-adjacent task so far. Before relying on this in production,
  run it against real KVM hardware with a real Firecracker binary and a
  real image pair, exactly as `node-agent/docs/design.md` §5c already
  asks for the cold-deploy path.
- **node-agent's own relay over the guest's real tap-device link** -
  `hotupgrade.rs`'s own tests use a real `TcpListener` on `127.0.0.1`
  standing in for the guest, not a real point-to-point `/30` (which
  needs a real tap device, which needs the VM boot above).
- One Windows-dev-sandbox-only wrinkle, not a real bug:
  `release_handler:make_permanent/1` on `{win32, nt}` (confirmed by
  decompiling its own abstract code) also tries to update a Windows
  *service* registration via `erlsrv` - real deployment-target Linux
  never runs that branch at all (`case os:type() of {win32, nt} -> ...;
  _ -> ok end`, straight from `release_handler`'s own source), but this
  dev sandbox does, and there's no real Windows service backing a plain
  `erlc`-compiled test node. `hot_upgrade_agent_test.gleam` accepts that
  *specific*, named failure as a pass (`install_release` - the actual
  hot-swap - has already fully succeeded by the time it can even occur)
  rather than masking it with a broader catch-all.

## Connection-draining safeguards

An in-place code load doesn't kill sockets, but a bad state migration or
a stuck process would. `gooey_upgrade_gate.erl` and the agent now wrap
the install in a gate; `docs/hot-upgrade-app-authors.md` is the guide for
app authors.

Flow, all reported as `EVENT <phase> <detail>` lines before the final
`OK <vsn>` | `ROLLEDBACK <reasons>` | `FAILED <reason>`:

1. **Pre-flight** - old code no live process still uses is purged; old
   code that is in use aborts the upgrade (`preflight_aborted`).
   Connection processes (from the app's `connections` MFA) that don't
   answer `sys:get_status` in time abort it too. Connection count is
   recorded.
2. **Suspend** - all connection processes are suspended, all-or-none; a
   timeout resumes everything and aborts cleanly.
3. **Install, not permanent** - `release_handler:install_release`. The
   generated relup uses `soft_purge`, so a process still in old code
   refuses the load rather than being killed.
4. **Migrate** - processes outside the release_handler's supervision
   tree (release_handler only sees supervised processes) get
   `sys:change_code` from the agent, using the module's `code_change`.
5. **Health window** - the release stays un-permanent while the gate
   watches: lost connections (ratio), abnormal exits, error-level log
   events, and the app's health MFA.
6. **Decide** - healthy: `make_permanent` (after a final check for old
   code `make_permanent` would hard-purge). Unhealthy: suspend,
   `install_release(previous)`, migrate with `{down, Vsn}`, resume, and
   verify. If rollback itself fails the agent returns
   `needs_cold_redeploy` and control-plane calls
   `Deps.on_needs_cold_redeploy`.

`hot_upgrade.gleam` stores every event in `hot_upgrade_events` (seq
1..n), sets the attempt `permanent`, `rolled_back`, or `errored`, and
only updates the instance's release on `permanent`.

Diffing also blocks modules with NIFs/ports (`on_load`, `load_nif`) so
they force a cold deploy, warns on functions that loop with a local
self-call inside `receive`, and gives `{advanced, Extra}` updates to
non-gen_server modules that export `system_code_change/4`.

### Harness

`test/control_plane/hot_upgrade_connections_test.gleam` boots a real
BEAM node running `test-fixtures/ws_app` (a minimal RFC6455 server, one
process per connection), opens `GOOEY_HARNESS_CONNECTIONS` (default 500)
real WebSockets, upgrades under load, and fails on any unexpected
disconnect. Scenarios: add a function, change state shape (both
directions), broken upgrade -> rollback, unhealthy upgrade -> rollback,
stuck process during suspend -> clean abort, two upgrades back to back.
It needs `erlc` and Linux OTP and uses fixed ports 4300-4351, 4498, 4499.

### On a real Firecracker VM

`node-agent-bare-metal.yml` with `checks=hot-upgrade` (manual dispatch,
runs on the self-hosted kvm runner) repeats the harness end to end on a
real VM, through the production path:

```bash
gh workflow run node-agent-bare-metal.yml --ref <branch> -f checks=hot-upgrade -f image_pipeline_run_id=<recent image-pipeline run>
```

- A hosted job exports the fixture app
  (`test/control_plane/hot_upgrade_bare_metal_fixtures.gleam`: a 1.0.0
  shipment with the guest agent staged, plus upgrade packages built by
  `hotupgrade.diff_releases` + `hot_upgrade.package_upgrade`) and bakes
  the release into image-pipeline's own rootfs
  (`image-pipeline/rootfs/swap-release.sh`).
- The kvm runner boots it through the real node-agent binary, holds 500
  WebSocket connections from the host (`node-agent/examples/ws_load.rs`)
  and applies `plan.txt` through `POST /vms/:id/hot-upgrade`: add a
  function (permanent), change every connection's state shape
  (permanent), an unhealthy release (rolled back). It fails on any
  disconnect, counter gap, or unexpected outcome
  (`node-agent/verify-hot-upgrade.sh`).

First passing run (2026-09-24, run 35944572571): 500 connections, 60,299
messages, 0 disconnects, 0 gaps; connections suspended for 18-22 ms per
upgrade, rollback completed in 1.1 s.

Getting there found three real bugs, all fixed:

1. **Host OTP versions leaked into the node.** The package's `.rel` and
   `start.boot` are generated on the control-plane host, and
   `install_release` loads the boot script's app specs - so after one
   upgrade the node reported the *host's* kernel/stdlib/sasl versions and
   env defaults. The guest agent now pins apps the package doesn't ship
   to the node's own versions and regenerates `start.boot` on the node
   (`pin_node_versions`/`make_boot`).
2. **Guest networking never worked.** node-agent's `ip=` kernel argument
   was missing its gateway field, so the kernel looked for a device
   named `off`, gave up after 12 s, and left `eth0` down. No VM was
   reachable over its tap link (the hot-upgrade relay included), and
   every boot lost 12 s. Fixed in `vm_manager.rs`'s `boot_args`; the
   fixture app now listens about 2 s after `POST /vms`.
3. **Guests wrote into the shared cached rootfs.** node-agent attached
   the content-addressed image read-write. Fixed separately (per-VM
   rootfs copies, PR #35).

**A restart keeps the upgrade.** The VM boots `entrypoint.sh` from its
image, not the release `RELEASES` marks permanent, and a VM's root disk is
ephemeral - so the upgraded code has to come from the upgraded release's
own image. `deploy_hot` builds and records that image
(`deploy/rootfs_image.gleam`, `release_images`) before touching any
instance, and advances the placement's `desired_release_id` once no
running instance is left on the old release; `deploy.restart_instance`
boots an instance on the release it is on now, from that image. See
`docs/cold-deploy.md` ("Recorded images and restarting an instance").

### Not verified

- Native Windows run of the harness: out of scope (production is Linux).
- gleam_otp actors: only detection of `system_code_change/4` is
  implemented, not tested against a real actor.
- Cold-redeploy fallback is a callback; production wiring to
  `deploy_cold` is not done.

## Automatic rollback

A hot upgrade that breaks after it loads is rolled back without anyone
stepping in. The mechanism is `release_handler`'s own: the relups carry
down instructions (`appup.gleam`), the new release is installed but not
made permanent until its soak window passes, and a rollback is
`install_release(<previous>)`.

### Who decides

The node does. The guest agent watches the soak window next to the code
it judges, so a partition between it and the control plane can't change
the outcome. Within the window (`GateConfig`, 60s by default) it fails
the upgrade on:

- the release app leaving `application:which_applications()`;
- a crash loop: `max_restarts` supervisor child restarts within
  `restart_window_ms` (5 in 10s by default), or any supervisor giving up
  (`reached_max_restart_intensity`). The gate's logger handler is a
  minimal supervisor-restart capture, kept self-contained so the
  "supervisor restart event capture" task can replace it;
- `health_failures` consecutive failed health probes (3 by default).
  Each probe runs in its own process and fails after `health_timeout_ms`,
  so a hung app fails its probes instead of hanging the agent;
- connection processes dying or disappearing, as before.

Restarts and failed probes in the first `grace_ms` (2s) don't count: a
restart burst while new code warms up isn't a crash loop. Counting any
error-level log event is now opt-in (`max_error_reports: -1` by
default), because one crash report on its own is too noisy.

### What happens when it fails

1. **In place.** The agent migrates the processes it manages back with
   `code_change({down, OldVsn}, ...)` - in the *newer* code, before the
   old code loads, which is OTP's own downgrade order - then
   `install_release(<previous>)` does the same for supervised processes.
   A short check confirms the node is healthy again: `ROLLEDBACK`.
2. **OTP restarts the node.** If the install itself fails after the
   relup's point of no return (a crash inside `code_change`),
   `release_handler` restarts the node in place, on the release that is
   still permanent. The agent reports this as a rollback. The app's
   in-memory state is lost.
3. **The node is restarted.** If the in-place rollback fails, the agent
   answers `FAILED needs_restart` and stops its node. If the node went
   away on its own (it halted), node-agent's relay reports `lost`.
   - A `lost` connection isn't taken as a dead node on its own: the
     control plane asks the guest's `STATUS` first. A node OTP restarted
     in place answers that it is back on the old release.
   - Only a VM that has actually stopped is restarted, with
     `deploy.restart_instance`. That boots the instance's recorded
     release, which is still the old one because the upgrade never
     became permanent.
4. **Cold redeploy.** If the restart fails too, the attempt is
   `rollback_failed` and `Deps.on_needs_cold_redeploy` runs - the cold
   redeploy of the previous release, and the alert.

### Control plane (`hot_rollout.gleam`)

A rollout is a `hot_deploys` row. It and each instance's attempt move
through `upgrading -> soaking -> permanent (committed)` or
`rolling_back -> rolled_back | rollback_failed`, with every step and
every event persisted.

- **Relay:** node-agent's relay is asynchronous. `POST
  /vms/:id/hot-upgrade` returns 202 and `GET` on the same path returns
  the events so far, so the soak window isn't capped by one HTTP call and
  each phase is recorded as it happens.
- **Resume:** `hot_rollout.continue` both starts and resumes a rollout.
  `hot_upgrade.resume` runs it for every active rollout at startup.
  - An attempt still in flight is followed through node-agent's session.
  - If node-agent restarted and lost the session, the guest's own
    `STATUS` says how the last upgrade ended; `in_progress` means the
    node never finished and came back on its permanent release.
- **Halting:** one instance at a time. The first that doesn't commit
  halts the rollout, and every instance it already committed is rolled
  back with `DOWNGRADE` (`POST /vms/:id/hot-downgrade`).
- **Deploy lock:** a partial unique index allows one active rollout per
  placement. Two quick cycles over the same processes could leave them
  on code the next load purges.
- **No flapping:** no new rollout for `rollback_cooldown_seconds` after
  a rollback. A release that rolled back isn't tried again unless
  `deploy_hot` is called with `force: True`.
- **Old releases stay:** the agent never calls `remove_release`, so the
  old release's files exist for as long as a rollback might need them.

### What a rollback can't undo

Only in-VM code and process state go back. Database migrations, files the
new code wrote, and messages already sent to other nodes stay changed.
`docs/hot-upgrade-app-authors.md` spells this out for app authors.

### Verified

- `hot_upgrade_rollback_test` runs a real OTP application with a counter
  in a `gen_server` (`test-fixtures/rollback_app`) against the real
  agent, one broken v2 per scenario: crash in `code_change`, crash loop,
  unhealthy, hang, halt.
  - Every one ends with 1.0.0 permanent, the health check passing and
    recovery within the time bound.
  - The counter survives wherever the node itself didn't restart.
  - A healthy v2 commits, a concurrent upgrade is refused, a repeated one
    is a no-op, and a committed one downgrades on request.
- `hot_rollout_test` covers the state machine against a scripted
  node-agent: commit, node rollback, lost node restarted, failed restart
  alerting, multi-node halt with revert, resume from node-agent and from
  the guest, the lock, and the start policy.
- On a real Firecracker VM, `node-agent-bare-metal.yml` with
  `checks=rollback` applies every broken v2, and then the healthy one,
  to one VM through node-agent's API. First passing run (2026-09-24, run
  35988669561):
  - unhealthy, crash loop and hang were rolled back in 2-6 s with the
    counter intact;
  - the crash in `code_change` restarted the node in place on v1 in
    under a second;
  - the halted node came back on v1 after a VM restart;
  - the healthy v2 was committed.

### Bugs this found

- **Rollback to a real OTP application failed:** there was no
  `releases/<previous>/start.boot`. The agent now writes one when it
  bootstraps `release_handler`.
- **A crash in `code_change` was reported as "install refused":**
  `release_handler` was in fact restarting the node.
- **A node that restarts in place can beat its own reply:** on the
  1-vCPU VM, OTP's restart after a crash in `code_change` killed the
  agent before it sent its verdict. Two fixes:
  - The agent now replies the moment it sees the restart, before
    touching the file system (the file server goes down with the node).
  - A lost connection is checked against the guest's `STATUS` before any
    restart. Restarting here would have hit a VM that was still running
    and raised a false `rollback_failed` alert.
- **The two down-migration paths disagreed:** processes the agent
  migrated itself ran `code_change({down, _})` in the older code, while
  `release_handler` runs it in the newer code. Both now use OTP's order,
  and the fixtures and app-author guide follow it.

### Not done

- **Nothing calls it yet.** `deploy_hot`, `resume` and the
  `restart_instance` / `on_needs_cold_redeploy` callbacks have no
  production caller (the API layer is still a placeholder).
- **No distributed Erlang link.** The brief's `net_kernel:monitor_nodes`
  signal is covered by node-agent's view instead: the relay reports
  `lost`, and the VM status says stopped. The control plane doesn't hold
  that link to tenant nodes.

## Deliberately out of scope (this task's, not this module's job)

- **Automatic retry** - a rollout that rolled back is never retried on
  its own (see "Automatic rollback" above); retrying is a deliberate
  `deploy_hot(..., force: True)`.
- **Rollout ordering across a multi-node fleet** - `deploy_hot` upgrades
  every matching instance in one pass, sequentially, in whatever order
  `instances.list_for_placement` returns them. No canary/staged-rollout
  policy exists yet; the placement engine and scheduler weren't
  consulted for this task, since a hot upgrade doesn't create or move any
  placement.
- **A specific `Extra` value for `{update, Mod, {advanced, Extra}}`** -
  `hotupgrade.gleam`'s own `module_diff.gleam` already documents this as
  always `[]`, a placeholder; unchanged by this task.

## Where things live

- `src/control_plane/hot_upgrade.gleam` - orchestration
  (`deploy_hot`), staging (`stage_guest_agent`), and packaging
  (`package_upgrade`).
- `priv/guest_agent/gooey_upgrade_gate.erl` - pre-flight, migration
  and health-gate (soak window) logic.
- `src/control_plane/hot_rollout.gleam` - the rollout state machine;
  `persistence/hot_deploys.gleam` - its rows.
- `node-agent/src/upgrade_sessions.rs` - the asynchronous relay.
- `test/control_plane/hot_upgrade_rollback_test.gleam`,
  `test/control_plane/hot_rollout_test.gleam`,
  `node-agent/verify-hot-upgrade-rollback.sh` - automatic rollback, on a
  real node, against a scripted node-agent, and on a real VM.
- `src/control_plane/persistence/hot_upgrade_events.gleam` - per-attempt
  event log.
- `src/control_plane/hot_upgrade_ffi.erl` - the one extra FFI call this
  task needed beyond `hotupgrade.gleam`'s own (`systools:make_script/2`).
- `priv/guest_agent/gooey_upgrade_agent.erl` - the guest-side agent
  itself.
- `src/control_plane/persistence/hot_upgrade_attempts.gleam` - per-
  instance attempt tracking.
- `src/control_plane/deploy/node_agent_client.gleam`'s `hot_upgrade` -
  the control-plane -> node-agent HTTP call.
- `node-agent/src/hotupgrade.rs` - the node-agent -> guest TCP relay.
- `node-agent/src/api.rs`'s `POST /vms/:id/hot-upgrade` route.
- `node-agent/verify-hot-upgrade.sh`, `node-agent/examples/ws_load.rs`,
  `test/control_plane/hot_upgrade_bare_metal_fixtures.gleam` - the real
  VM check.
- `node-agent/verify-hot-upgrade.sh`, `node-agent/examples/ws_load.rs`,
  `test/control_plane/hot_upgrade_bare_metal_fixtures.gleam` - the real
  VM check.
- `test/control_plane/hot_upgrade_agent_test.gleam` - the real,
  end-to-end zero-restart proof.
- `test/control_plane/hot_upgrade_test.gleam` - `stage_guest_agent`/
  `package_upgrade` unit coverage.
