# control-plane

The Gooey control plane: a Gleam/OTP application responsible for
clustering, deploy scheduling, build ingestion, and the control-plane API.
See the [root README](../README.md) for how this fits with the rest of
Gooey.

## Layout

- `src/gooey.gleam` — entry point; boots the top-level supervisor and blocks.
- `src/control_plane/supervisor.gleam` — top-level `one_for_one` supervisor.
- `src/control_plane/clustering/` — distributed Erlang connectivity to
  registered data-plane nodes (implemented; see below).
- `src/control_plane/scheduling.gleam` + `src/control_plane/scheduling/` —
  deploy scheduler and placement engine (implemented; see below). Wired
  into the cold-deploy flow below - `deploy.deploy_cold` calls
  `request_placement` before provisioning anything.
- `src/control_plane/deploy.gleam` + `src/control_plane/deploy/` — the
  standard (cold) deploy flow: artifact retrieval, scheduler-driven node
  selection, node-agent provisioning, health-check gating, and cutover
  (implemented; see below).
- `src/control_plane/hotupgrade.gleam` + `src/control_plane/hotupgrade/` —
  release-to-release code diffing for hot upgrades: `.appup`/`relup`
  generation and a report naming anything that can't be safely hot-
  upgraded (implemented; see below).
- `src/control_plane/hot_upgrade.gleam` — the hot-upgrade deploy strategy
  itself: packages `hotupgrade.gleam`'s own diff/relup output and drives
  every running instance of an app/region through a real, in-place
  `release_handler` code swap, rolled back automatically when an upgrade
  fails its soak window (implemented; see below).
- `priv/guest_agent/gooey_upgrade_agent.erl` — the small, dependency-free
  Erlang module that actually runs `release_handler` inside a deployed
  release's own BEAM node, staged into every shipment by
  `hot_upgrade.stage_guest_agent`.
- `src/control_plane/build.gleam` — placeholder actor giving the
  supervision tree a home for build orchestration once a caller for it
  exists (see below).
- `src/control_plane/build/` — Gleam project ingestion, safe tar
  extraction, `gleam.toml` parsing/validation, and erlang-shipment build
  orchestration (implemented; see below). Not yet wired into
  `build.gleam`'s actor - nothing calls it yet (no transport delivers a
  pushed project or triggers a build; that's the control-plane API
  task, still a placeholder).
- `src/control_plane/api.gleam` — control-plane API surface (placeholder).
- `src/control_plane/persistence/` — Postgres-backed data-access layer
  (implemented; see below).
- `src/control_plane/wireguard.gleam` — deterministic WireGuard overlay-IP
  assignment (implemented; see below). The mesh automation itself is the
  standalone [`wireguard/`](../wireguard/) prototype, not part of this
  Gleam app.

scheduling/build/api are currently no-op actors; they exist to give the
supervision tree a stable shape before real behaviour lands.

## Design docs

- [`docs/data-model.md`](docs/data-model.md) — orgs/projects/apps/deploys
  schema (organizations, projects, applications, releases, placements,
  instances, nodes, regions), validated against the hot-upgrade,
  autoscaling, and cross-region-state workflows.
- [`docs/clustering.md`](docs/clustering.md) — the distributed-Erlang
  connectivity design: per-node cookies, hidden connections, why TLS
  distribution is deferred to the WireGuard mesh task, and the
  environment limitation that shaped how it's tested.
- [`docs/wireguard-mesh.md`](docs/wireguard-mesh.md) — the WireGuard
  overlay mesh design: full-mesh topology, per-node keypairs, deterministic
  overlay-IP assignment, `wg syncconf`-based reconciliation, and the real
  two-container verification that was run (handshake, ping, tcpdump,
  node churn).
- [`docs/build-ingestion.md`](docs/build-ingestion.md) — Gleam project
  ingestion: the input-contract decision (plain tar, not gzip), the
  zip-slip/symlink/resource-limit guards and why each is safe to test the
  way it's tested, and the `gleam.toml`-vs-`manifest.toml` scope boundary.
- [`docs/build-orchestration.md`](docs/build-orchestration.md) — turning
  an ingested project into a versioned, storable erlang-shipment
  artifact: the sandboxed build, the hardening choices behind its
  `docker run` invocation (and the real failures each one traces to),
  artifact naming, and the real end-to-end verification that runs it in
  a clean Erlang-only container.
- [`docs/deploy-scheduling.md`](docs/deploy-scheduling.md) — the deploy
  scheduler and placement engine: the pure placement algorithm, why it's
  wrapped in an actor (concurrent reservation, not just decision-making),
  and the deliberately open integration seam for feeding it real node
  capacity.
- [`docs/cold-deploy.md`](docs/cold-deploy.md) — the standard (cold) deploy
  flow: why it talks to node-agent over plain HTTP (not distributed
  Erlang, despite the task brief's own assumption), the per-release rootfs
  image build, health-check gating's real limits, and cutover/rollback
  semantics.
- [`docs/hot-upgrade-diffing.md`](docs/hot-upgrade-diffing.md) — release-to-
  release code diffing: the classification rules behind `.appup`/`relup`
  generation, the two real `systools`/`gleam export erlang-shipment` gaps
  found empirically (no `.rel` file, `.appup` must exist before `relup`
  generation), and why fixtures use plain Erlang instead of Gleam.
- [`docs/edge-tls.md`](docs/edge-tls.md) — HTTPS for app domains: ACME
  issuance and renewal (Pebble-verified), the edge proxy's per-SNI TLS,
  how certificates reach the edges, and what isn't done yet.
- [`docs/edge-routing.md`](docs/edge-routing.md) — routing requests to a
  ready instance: the table the control plane keeps current at each edge,
  forwarding over pooled connections, sticky WebSockets, and how cold
  rolling deploys, hot upgrades and rollbacks play out (verified under
  load).
- [`docs/node-observability.md`](docs/node-observability.md) — the runtime
  health of every tenant BEAM node (processes, memory, reductions, mailboxes,
  supervision tree): sampled in the guest, relayed by node-agent, collected
  here; the snapshot schema, the overhead, and how it was checked against
  `recon` and the observer backend.
- [`docs/observe-storage.md`](docs/observe-storage.md) — where that runtime
  health is kept (Postgres: samples, rollups, snapshot bodies, retention) and
  the query API the web UI polls or subscribes to, with its measured latency
  for 50 VMs.
- [`docs/edge-failover.md`](docs/edge-failover.md) — what happens when a node
  goes bad: node health from the control plane, the edge's own circuit
  breaker, retrying safe requests elsewhere within a budget, slow-start rejoin,
  and the error objective it is tested against.
- [`docs/hot-upgrade-deploy.md`](docs/hot-upgrade-deploy.md) — the hot-
  upgrade deploy strategy: how control-plane reaches a guest VM's own
  BEAM node at all (node-agent, not control-plane, shares a host with
  every VM it starts), the guest agent's wire protocol, four real
  `release_handler` behaviors found only by decompiling its own abstract
  code, and the real zero-restart/pid-preservation proof this was
  verified against.

## Persistence layer

Postgres, migrated with [cigogne](https://hexdocs.pm/cigogne/), queried
with typed functions generated by [squirrel](https://hexdocs.pm/squirrel/)
from plain `.sql` files, executed over [pog](https://hexdocs.pm/pog/).

- `priv/migrations/` — the migration history. One SQL file per migration,
  each with an `up` and `down` section (see the files for the format
  cigogne expects). This is the schema from `docs/data-model.md` §2.
- `src/control_plane/persistence/sql/*.sql` — one query per file, the
  input to squirrel.
- `src/control_plane/persistence/sql.gleam` — **generated**, do not edit
  by hand. Regenerate with `gleam run -m squirrel` after adding/changing a
  query or a migration; `gleam run -m squirrel check` (also run in CI)
  fails if it's stale.
- `src/control_plane/persistence/{organizations,projects,applications,regions,releases,nodes,placements,instances}.gleam`
  — hand-written typed wrappers around the generated queries, using the
  opaque ID types from `ids.gleam` instead of raw UUIDs and the
  `PersistenceError` type from `error.gleam` (unique/foreign-key/not-null
  violations, not found, ...) instead of raw `pog.QueryError`.
  `placements`/`instances` wrap tables that existed since the initial
  migration but had no Gleam caller until the cold-deploy-flow task - see
  `docs/cold-deploy.md`.
- `src/control_plane/persistence/db.gleam` — connection pool config, read
  from `DATABASE_URL` (and optionally `DATABASE_POOL_SIZE`).

### Local setup

```sh
docker compose up -d                                          # start Postgres (localhost:5433)
export DATABASE_URL=postgres://gooey:gooey@localhost:5433/gooey
gleam run -m cigogne all                                       # apply migrations
gleam test                                                     # run everything, including persistence tests
```

Persistence tests need `DATABASE_URL` pointed at a migrated database (the
one from `docker compose up` above works). Each test runs inside a
transaction that's always rolled back, so tests don't need a fresh
database between runs and can't leave rows behind - see
`test/control_plane/persistence/test_support.gleam`.

If you change the schema: add a new migration (`gleam run -m cigogne new --name <name>`,
fill in its `up`/`down` sections), apply it (`gleam run -m cigogne all`),
then regenerate the typed queries (`gleam run -m squirrel`).

## Clustering

Distributed-Erlang connectivity from the control plane to registered
data-plane nodes. See [`docs/clustering.md`](docs/clustering.md) for the
design and its deliberately deferred concerns.

- `src/control_plane/clustering/node_connector.gleam` — one actor per
  node, owning that node's connect/monitor/backoff state machine.
- `src/control_plane/clustering/manager.gleam` — starts/stops connectors
  by reconciling against `nodes.list_all`, and answers status queries.
- `src/control_plane/clustering.gleam` — wires the two together (plus a
  `factory_supervisor` for dynamically starting connectors) into one
  `ChildSpecification` for the top-level supervisor.

`test/control_plane/clustering/node_connector_test.gleam`'s own doc
comment explains why those tests inject a fake connect function instead
of using real BEAM peer nodes, and what that does and doesn't prove.

## Build ingestion

Safely extracting a pushed Gleam project and parsing/validating its
`gleam.toml`. See [`docs/build-ingestion.md`](docs/build-ingestion.md)
for the design and the decisions the task brief asked to be made and
flagged rather than guessed.

- `src/control_plane/build/ingest.gleam` — safe tar extraction: lists an
  archive's entries and validates every one (no path traversal, no
  symlinks, size/count limits) before any file is written.
- `src/control_plane/build/tar_ffi.gleam` +
  `control_plane_build_tar_ffi.erl` — thin typed wrapper around Erlang's
  `erl_tar`.
- `src/control_plane/build/manifest.gleam` — `gleam.toml` parsing (via
  `tom`) into a typed `Manifest`, deliberately not `manifest.toml` (the
  resolved lockfile - a different file, out of scope here).
- `src/control_plane/build/project.gleam` — structural validation of an
  already-extracted directory (`src/` exists, entrypoint module matches
  the project name) into a typed `ProjectDescriptor`.

## Build orchestration

Running `gleam export erlang-shipment` for an ingested project inside an
isolated Docker sandbox, packaging the output, and publishing it to object
storage as a versioned `Release`. See
[`docs/build-orchestration.md`](docs/build-orchestration.md) for the full
pipeline, the sandbox hardening choices, and the real end-to-end
verification.

- `src/control_plane/build/orchestrate.gleam` — the pipeline itself.
- `src/control_plane/build/sandbox.gleam` — the hardened Docker sandbox
  that actually runs the build.
- `src/control_plane/build/hex_cache.gleam` — content-addressed cache in
  front of the sandbox: a rebuild with unchanged dependencies skips the
  sandboxed build entirely rather than re-fetching/recompiling. See
  `docs/build-orchestration.md`'s "Dependency caching" section for the
  design and the real measured speedup.
- `src/control_plane/build/compile_diagnostics.gleam` — structures a
  build's raw compiler output into `{severity, title, file, line, column,
  message}` diagnostics instead of a raw text dump, uploaded as JSON
  alongside the log. See `docs/build-orchestration.md`'s "Compile
  diagnostics" section for the parsing approach and why it's a text
  parser rather than a JSON compiler flag.
- `src/control_plane/build/artifact_storage.gleam` — S3-compatible object
  storage (works against Garage, MinIO, or real S3) via the `mc` CLI.
- `src/control_plane/build/shell.gleam` +
  `control_plane_build_shell_ffi.erl` — thin typed wrapper around
  spawning an external process, with a real, enforced timeout.
- `build-sandbox/Dockerfile` — the sandbox's own image (pinned by
  digest).
- `build-sandbox/fixtures/sample_multi_module_app/` — a real,
  multi-module sample app (with a real Hex dependency) used by
  `test/control_plane/build/orchestrate_test.gleam`'s end-to-end test.

### Local setup

Needs Docker in addition to Postgres (see above):

```sh
docker compose up -d postgres garage
./scripts/init-garage.sh                                       # one-time
export $(cat .garage-credentials | grep -v '^#' | xargs)
docker build -t gooey-build-sandbox:latest -f build-sandbox/Dockerfile build-sandbox/
export DATABASE_URL=postgres://gooey:gooey@localhost:5433/gooey
gleam test
```

**On Windows, run this from WSL, not native Git Bash/PowerShell** - confirmed
directly, not assumed: native Windows Erlang's own `/tmp` resolves to
`C:\tmp\...`, which doesn't line up with what Docker Desktop's Windows-side
integration actually bind-mounts for a `docker run -v /tmp/...:/workspace`
call, so the sandboxed build sees an empty mount and fails immediately with
`error: Project not found ... unable to find gleam.toml` - not a real
problem with the project, just the wrong path resolving on each side of the
mount. Running from a WSL2 distro with Docker Desktop's WSL integration
enabled (`wsl -d <distro>`) uses the same `/tmp` on both sides and works
correctly - this is how `hex_cache_sandbox_test.gleam` and
`orchestrate_test.gleam` are actually exercised.

## Cold deploy flow

Wires build artifact retrieval, scheduler-driven node selection, node-agent
provisioning, health-check gating, and cutover into `deploy.deploy_cold`.
See [`docs/cold-deploy.md`](docs/cold-deploy.md) for the full pipeline, the
two places the task brief's own assumptions didn't match what node-agent
and image-pipeline actually built, and the real, documented limits of
health-check gating and the scheduler capacity resync.

- `src/control_plane/deploy.gleam` — the pipeline itself.
- `src/control_plane/deploy/node_agent_client.gleam` — HTTP client to
  node-agent's own local API (`POST /vms`, `GET /vms/:id`, ...) - plain
  HTTP, not distributed Erlang (node-agent never joins the BEAM cluster).
- `src/control_plane/deploy/rootfs_builder.gleam` — the injectable
  per-release rootfs image build step (wraps `image-pipeline/rootfs/
  build-rootfs.sh`).

### Local setup and testing against a real node-agent

Needs Docker, Postgres, and Garage (see above), plus a running node-agent
to provision against. `firecracker`/KVM itself isn't available in most dev
environments, so tests run against the real `node-agent` binary pointed at
a small stand-in for Firecracker's own API instead
(`../node-agent/test-harness/`) - the same technique the node-agent task's
own verification used (see `docs/cold-deploy.md`'s "Verification" section):

```sh
docker compose up -d postgres garage
./scripts/init-garage.sh                                       # one-time
export $(cat .garage-credentials | grep -v '^#' | xargs)
export DATABASE_URL=postgres://gooey:gooey@localhost:5433/gooey

# Build and run a node-agent test container against a fake Firecracker API
# stand-in (see ../node-agent/test-harness/Dockerfile) - stages a dummy
# kernel/rootfs/erts image at /var/lib/gooey/test-images/dummy for the
# test fixtures to reference.
docker build -t node-agent-test -f ../node-agent/test-harness/Dockerfile ../node-agent
docker run -d --name node-agent-test --cap-add=NET_ADMIN --device=/dev/net/tun \
  -p 17777:7777 node-agent-test
export NODE_AGENT_TEST_HOST=127.0.0.1
export NODE_AGENT_TEST_PORT=17777

gleam test
```

## Hot-upgrade code diffing

Compares two `gleam export erlang-shipment` builds and generates the
`.appup`/`relup` OTP's hot-upgrade mechanism needs, or refuses to (with a
report naming exactly why) when a change can't be safely hot-upgraded at
all. See [`docs/hot-upgrade-diffing.md`](docs/hot-upgrade-diffing.md) for
the classification rules and the real `systools`/`beam_lib` behavior this
was built against.

- `src/control_plane/hotupgrade.gleam` — the orchestration (`diff_releases`).
- `src/control_plane/hotupgrade/module_diff.gleam` — the classification
  logic (pure, no I/O).
- `src/control_plane/hotupgrade/beam_analysis.gleam` +
  `control_plane_hotupgrade_beam_ffi.erl` — typed `.app`/`.beam` reads.
- `src/control_plane/hotupgrade/appup.gleam` / `rel_file.gleam` /
  `relup.gleam` — `.appup` generation, `.rel` synthesis, and the
  `systools:make_relup/4` wrapper.

Needs no external services - `test/control_plane/hotupgrade_test.gleam`'s
fixtures compile plain Erlang source with the real `erlc` into real
shipment-shaped directories at test time:

```sh
gleam test
```

## Hot-upgrade deploy strategy

Packages `hotupgrade.gleam`'s own diff/relup output and drives every
currently-running instance of an app/region through a real, in-place
`release_handler` code swap - no VM restart, no process restart for
anything the appup didn't touch. See
[`docs/hot-upgrade-deploy.md`](docs/hot-upgrade-deploy.md) for the full
design, including the reachability problem (node-agent, not control-
plane, is the only thing that shares a host with a VM it started) and
four real `release_handler` behaviors found only by decompiling its own
abstract code. An upgrade soaks before it is made permanent, and one
that breaks - crash loop, failed health checks, a hung app, a crash in
`code_change`, a node that halts - is rolled back automatically, one
rollout at a time, with every step recorded ("Automatic rollback" in the
same doc).

- `src/control_plane/hot_upgrade.gleam` — orchestration (`deploy_hot`),
  guest-agent staging (`stage_guest_agent`), and packaging
  (`package_upgrade`).
- `src/control_plane/hot_upgrade_ffi.erl` — the one extra FFI call this
  needed beyond `hotupgrade.gleam`'s own (`systools:make_script/2`).
- `priv/guest_agent/gooey_upgrade_agent.erl` — runs *inside* a deployed
  release's own BEAM node; the thing that actually calls
  `release_handler`.
- `src/control_plane/hot_rollout.gleam` — the rollout state machine
  (`upgrading -> soaking -> committed | rolling_back -> rolled_back |
  rollback_failed`), resumable after a restart.
- `src/control_plane/persistence/hot_deploys.gleam` and
  `hot_upgrade_attempts.gleam` — per-rollout and per-instance records;
  `hot_upgrade_events.gleam` — every step each node reported.
- `src/control_plane/deploy/node_agent_client.gleam`'s
  `start_hot_upgrade`/`upgrade_progress`/`start_hot_downgrade`/
  `release_status` — the control-plane -> node-agent HTTP calls.
- `../node-agent/src/hotupgrade.rs`, `upgrade_sessions.rs` and the
  `/vms/:id/hot-upgrade`, `/hot-downgrade` and `/release-status` routes
  in `../node-agent/src/api.rs` — the node-agent -> guest relay.

Needs no external services for the core proof - `test/control_plane/
hot_upgrade_agent_test.gleam` compiles real fixtures and boots a real,
separate `erl` node as "the guest" at test time (like
`hotupgrade_test.gleam` above), the same real `release_handler` sequence
production uses:

```sh
gleam test
```

`test/control_plane/hot_upgrade_test.gleam` covers `stage_guest_agent`/
`package_upgrade` directly (also no external services). Exercising
`hot_upgrade.deploy_hot` itself needs the same Postgres/Garage/node-agent
setup as the cold-deploy flow above.

## Development

```sh
gleam build # Compile the project
gleam run   # Run the project (needs DATABASE_URL, see above)
gleam test  # Run the tests (needs DATABASE_URL, see above)
```
