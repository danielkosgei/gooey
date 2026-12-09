# gooey

Gooey is a small PaaS: users push a Gleam project and it gets built,
scheduled onto a node, and exposed to the internet through an edge proxy.
This repo is a **mono-repo** containing every Gooey component.

## Topology decision: mono-repo

We're early — one component (`control-plane`) exists and the rest are
still placeholders — so a mono-repo with one top-level directory per
component is the pragmatic default: it's easiest to keep in sync while the
architecture (protocols between control-plane and node-agent especially)
is still moving, and it makes cross-component changes (e.g. a wire-protocol
change touching `control-plane` and `node-agent` together) a single PR
instead of a coordinated multi-repo release. This was a deliberate
tradeoff for a small team at an early stage, not an assumption that it's
the permanent answer — revisit it if/when a component's release cadence,
build time, or ownership diverges enough that shared history and shared CI
stop paying for themselves. Splitting a directory out to its own repo
later is cheap; merging repos back together is not, so we're erring
towards staying merged for now.

## Architecture

```
                    ┌──────────────┐
                    │  control-plane │
                    │   (Gleam/OTP)  │
                    └──────┬───────┘
                           │ schedules deploys,
                           │ distributed Erlang
                           ▼
   ┌────────┐        ┌──────────────┐        ┌────────────┐
   │  cli   │──API──▶│              │◀──API──│  web (ui)  │
   └────────┘        │ control-plane │        └────────────┘
                      └──────┬───────┘
                             │ placement decisions
                             ▼
                      ┌──────────────┐
                      │  node-agent   │  (runs on every worker node)
                      │    (Rust)     │
                      └──────┬───────┘
                             │ routes to running apps
                             ▼
                      ┌──────────────┐
                      │  edge-proxy   │  (terminates public traffic)
                      │  (Gleam/OTP)  │
                      └──────────────┘
```

## Components

| Component | Directory | Language | Status | What it does |
|---|---|---|---|---|
| Control plane | [`control-plane/`](control-plane/) | Gleam/OTP | In progress | Org/project/app/deploy data model + Postgres persistence layer, distributed-Erlang clustering, Gleam project ingestion (safe tar extraction, `gleam.toml` parsing/validation), and erlang-shipment build orchestration (sandboxed builds, S3-compatible artifact storage) are implemented; the scheduler and API are still placeholders. See its [README](control-plane/README.md). |
| Edge proxy | [`edge-proxy/`](edge-proxy/) | Gleam/OTP | In progress | Terminates TLS for app domains (certificate per SNI name, obtained and renewed over ACME by the control plane and pushed to the edges), answers ACME HTTP-01 challenges, redirects HTTP to HTTPS, and routes each request to a ready instance of the app (HTTP/1.1 and HTTP/2, pooled upstream connections, sticky WebSockets, deploy-aware). See [`control-plane/docs/edge-tls.md`](control-plane/docs/edge-tls.md) and [`control-plane/docs/edge-routing.md`](control-plane/docs/edge-routing.md). |
| Node agent | [`node-agent/`](node-agent/) | Rust | In progress | Firecracker microVM lifecycle (boot/stop/monitor, image cache, tap networking) is implemented; receiving placement decisions from the control plane isn't wired up yet (exposes its own HTTP API for that instead of distributed Erlang - see [its docs](node-agent/docs/design.md)). Will eventually absorb the [`wireguard/`](wireguard/) bootstrap/reconcile prototype. |
| CLI | [`cli/`](cli/) | Rust | Placeholder | Developer-facing CLI for the control-plane API (deploys, logs, project management). |
| Image pipeline | [`image-pipeline/`](image-pipeline/) | Rust + shell/Docker | In progress | Builds the minimal kernel + rootfs image node-agent boots every Firecracker microVM from (init process, reproducible kernel/rootfs builds, size/boot-time verification). See [its docs](image-pipeline/docs/design.md). |
| Web UI | [`web/`](web/) | Gleam (JavaScript) + Lustre | Live supervision-tree view | Dashboard for orgs/projects/apps/deploys. Today: the live supervision tree of a VM's applications - see [`web/README.md`](web/README.md). |

"Placeholder" means: the directory exists, the toolchain builds a
`Hello, world!`-equivalent binary, and shared formatting/linting is wired
up — no real behaviour yet. This is deliberate: it gives later work on
each component an obvious home without guessing at boundaries that the
real design tasks (data model, scheduler, auth) haven't settled yet.

[`wireguard/`](wireguard/) isn't a component with its own toolchain like
the ones above - it's a small set of standalone shell scripts (node
keypair bootstrap + mesh reconciliation) prototyping logic that belongs
in `node-agent/` once that's built. See its own README and
[`control-plane/docs/wireguard-mesh.md`](control-plane/docs/wireguard-mesh.md).

## Prerequisites

- [Gleam](https://gleam.run/getting-started/installing/) 1.18.x and Erlang/OTP (for `control-plane/`)
- [Docker](https://docs.docker.com/get-docker/) and Docker Compose (runs `control-plane/`'s Postgres for local dev/tests)
- [Rust](https://www.rust-lang.org/tools/install) via `rustup` (for `node-agent/`, `cli/`)
- [Go](https://go.dev/dl/) 1.24+, Linux only (installs Pebble for `control-plane/`'s certificate tests - see [`control-plane/docs/edge-tls.md`](control-plane/docs/edge-tls.md#testing))
- [Node.js](https://nodejs.org/) 22+ (for `web/`'s bundler and end-to-end tests)
- [pre-commit](https://pre-commit.com/#install) (for the shared git hooks below)

## Quickstart

```sh
git clone <this-repo> gooey && cd gooey

# Install the shared git hooks (formatting/linting, run automatically on commit)
pre-commit install

# Build & test every component that exists today
(cd control-plane && docker compose up -d && \
  export DATABASE_URL=postgres://gooey:gooey@localhost:5433/gooey && \
  gleam run -m cigogne all && gleam build && gleam test)
(cd edge-proxy && cargo build && cargo test)
(cd node-agent && cargo build && cargo test)
(cd cli && cargo build && cargo test)
(cd web && npm ci && npm run build && npm test)
```

## Per-component commands

### control-plane (Gleam)

Needs Postgres for `gleam test`/`gleam run` (not for `gleam build`) - see
[`control-plane/README.md`](control-plane/README.md#persistence-layer) for
the one-time `docker compose up` + migrate setup.

```sh
cd control-plane
gleam build             # compile
gleam test               # run tests
gleam run                # run the app
gleam format --check src test  # check formatting (gleam format to fix)
```

### edge-proxy (Gleam)

Needs nothing running - its tests use real sockets on ephemeral ports.

```sh
cd edge-proxy
gleam build
gleam test
gleam format --check src test
```

### node-agent, cli (Rust)

Same commands for each, run from that component's directory:

```sh
cargo build               # compile
cargo test                 # run tests
cargo fmt -- --check       # check formatting (cargo fmt to fix)
cargo clippy --all-targets -- -D warnings  # lint
```

### web (Gleam + Lustre)

Unit tests need nothing running; the end-to-end test needs the control
plane's Postgres (see [`web/README.md`](web/README.md#end-to-end-test)).

```sh
cd web
npm ci                    # esbuild, Playwright
npm run build             # gleam build + bundle into dist/
npm test                  # unit tests
gleam format --check src test
npm run e2e               # Playwright against a real BEAM node and the control plane
```

## Shared tooling

- **Formatting**: each component uses its own native formatter
  (`gleam format` for Gleam, `cargo fmt` for Rust). There is no single
  cross-language formatter — that's expected in a mixed-language
  mono-repo.
- **Pre-commit hooks** (`.pre-commit-config.yaml`): run the formatter/linter
  for whichever component's files you actually touched, plus a few
  language-agnostic checks (trailing whitespace, merge conflict markers).
  Hooks are path-scoped so editing `cli/` never triggers `control-plane/`'s
  or `edge-proxy/`'s checks. Run `pre-commit install` once per clone, or
  `pre-commit run --all-files` to check everything on demand.
- **CI**: each component gets its own path-scoped workflow under
  `.github/workflows/` (`control-plane.yml`, `edge-proxy.yml` and
  `image-pipeline.yml` exist so far, since those are the components with
  real CI needs yet). Wiring
  up the rest, and any cross-repo CI concerns, is tracked separately.
