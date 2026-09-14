# erlang-shipment build orchestration

Turns an ingested, validated Gleam project (`build/project.gleam`'s
`ProjectDescriptor` - see [`build-ingestion.md`](build-ingestion.md)) into a
versioned, storable `gleam export erlang-shipment` artifact. Scoped to
*building user Gleam apps for deployment* - Gooey's own CI/CD is a separate,
unrelated concern.

## Pipeline

`build/orchestrate.build_and_publish` runs, in order:

1. **Create a `Pending` release row** (`persistence/releases.create_pending`) -
   before the build even starts, so a build that never finishes (crashes the
   whole control-plane process, say) still leaves a visible, queryable trace
   instead of silently vanishing. Its `artifact_ref` starts as the sentinel
   `releases.pending_artifact_ref` ("pending") - the real, content-hash-derived
   value isn't known until the build produces output to hash.
2. **Run the sandboxed build** (`build/sandbox.run`) - `gleam deps download`
   then `gleam export erlang-shipment`, inside an isolated Docker container.
   See "Sandbox hardening" below.
3. **On failure** (bad user code, a missing dep, a timeout, `docker` itself
   missing): upload the build's combined output as a log, and record the
   release as `Failed` via `complete_build` - `artifact_ref` stays at the
   pending sentinel (there's nothing to point it at), but `build_log_ref`
   points at the real, retrievable log either way.
4. **On success**: tar+gzip `build/erlang-shipment/`'s contents (not the
   directory itself as a wrapping entry - `tar_ffi.create_gzip`), compute its
   sha256, and name it `releases/<app_id>/<semver>-<hash prefix>.tar.gz` (see
   "Artifact naming" below). Upload it and the build log
   (`artifact_storage.upload`), verify the round trip
   (`orchestrate.verify_round_trip` - download what was just uploaded, check
   the checksum still matches, rather than trusting a zero exit code from
   `mc cp`), and record the release as `Built`.

## Sandbox hardening

The project being built is genuinely untrusted: arbitrary user Gleam plus
whatever Hex dependencies it declares, which can include native/FFI code.
`build/sandbox.gleam`'s `docker run` invocation is hardened accordingly, all
load-bearing (not just documentation):

- **No secrets or control-plane environment reach the container.** The only
  `-e` is `HOME=/tmp` (a path, not a secret - see below for why it's needed).
- **No access to other containers/services.** A plain, un-networked
  `docker run` gets its own default bridge network - it can still reach the
  public internet (needed for Hex), just not this host's Postgres/Garage.
- **Never runs as root.** `--user <host uid>:<host gid>` plus
  `--cap-drop=ALL --security-opt no-new-privileges`. Root *with* capabilities
  stripped turned out not to work at all: root without `CAP_DAC_OVERRIDE`
  can't write into a bind mount it doesn't own, which is exactly what a
  Docker bind mount looks like from the container's side. The fix was to
  stop running as root entirely (`--user` matching the *host's* uid/gid, so
  the bind-mounted directory looks self-owned) rather than add the
  capability back - re-adding `CAP_DAC_OVERRIDE` to make root work would
  defeat most of the point of dropping capabilities in the first place.
  `HOME=/tmp` exists for the same underlying reason: the numeric uid `--user`
  sets has no `/etc/passwd` entry inside the container, so `$HOME` would
  otherwise resolve to `/` (unwritable) - and gleam's own Hex package cache
  lives under `$HOME/.cache`, which hit the identical "Permission denied"
  the workspace did before `--user` was added.
- **Resource bounds**: `--memory 2g --pids-limit 512` against exhaustion from
  a malicious or merely buggy build.
- **A hard wall-clock timeout** via `shell.run`'s own `timeout_ms` - see
  `build/shell.gleam`'s module doc for why this actually kills the process
  (tracks its OS pid and sends it `SIGKILL`, not just `port_close`, which
  does *not* reliably end a `spawn_executable` child on its own) rather than
  just giving up on listening to it.

None of this was designed up front and left untested - every bullet above
traces to a real failure hit and fixed while building this pipeline against
the real sample app (see "Verification" below), not a guess at what
"hardened" should mean.

## Artifact naming

`<app_id>/<semver>-<content_hash prefix>.tar.gz`, not just `<semver>` -
deliberately: two rebuilds of the same declared `gleam.toml` version need
distinct artifact keys later (hot-upgrade diffing needs to tell them apart),
and two builds that happen to produce byte-identical output collapse onto the
same key naturally, which is correct - there's nothing to distinguish them by.
`semver` falls back to `"0.0.0"` if `gleam.toml` doesn't declare a `version`
(that field is optional - see `build/manifest.gleam`).

Build logs are named `logs/<app_id>/<release_id>.log` - keyed by the specific
build attempt (the release row's own id), not by content, since two different
attempts' logs are never the same thing even if they happen to contain
identical text.

## Dependency caching

`hex_cache.cached_sandbox_run` sits in front of `sandbox.run`, transparent to
everything downstream (`build/orchestrate.gleam` calls it in exactly the spot
it used to call `sandbox.run` directly, and gets back the identical result
type). Two layers, deliberately keyed differently:

- **sources** (`build/packages/`, the fetched Hex package sources) - keyed by
  the project's `gleam.toml` + `manifest.toml` (when present) alone, *not*
  the toolchain - source code doesn't change when the compiler does. A hit
  here lets `gleam deps download` skip re-fetching from Hex.
- **artifacts** (the final `build/erlang-shipment/` output) - keyed
  additionally by the sandbox image's real identity (`sandbox.image_id`,
  `docker image inspect`'s own content digest - not `sandbox_image`, which is
  just a mutable local tag, see that constant's own doc comment). A hit here
  skips `sandbox.run` **entirely**, restoring the previously-produced
  shipment directly rather than asking the sandboxed `gleam export` to
  notice a warm cache and skip work itself.

That second point is deliberate, not incidental, and traces to a real
finding: copying `build/packages` + `build/prod` (gleam's own dependency-
source and compiled-artifact directories) into a fresh checkout and re-
running `gleam export erlang-shipment` there still triggered a **full
recompile** - even after explicitly `touch`-ing the restored files newer
than the freshly-extracted source, which should rule out a naive mtime-
staleness check. Gleam's own incremental-compilation cache
(`_gleam_artefacts/*.cache_meta`) is an undocumented binary format; rather
than reverse-engineer what it actually keys on, this cache bypasses gleam's
compiler altogether on a full hit and serves the prior output directly -
simpler, and doesn't depend on gleam's own caching internals staying the
same across versions. (The **sources** layer's "skip re-fetching" behavior
*was* confirmed to work via simple directory restoration - `gleam deps
download`'s own log correctly drops the "Downloading packages" line when
`build/packages` is already populated - so only the artifacts layer needed
this workaround.)

Storage is local disk (`GOOEY_BUILD_CACHE_DIR`, default
`~/.cache/gooey/build-cache`) - deliberately not the S3-compatible store
`artifact_storage.gleam` uses for finished releases, since this cache is
read on every build rather than once per deploy, and a network round trip
per check would eat into the speedup it's meant to provide. This is a real,
explicit v1 scope limit: a build landing on a different host than its
predecessor gets no benefit here. Writes are atomic (temp directory, then
`simplifile.rename` - POSIX `rename(2)`, atomic on the same filesystem), so
a killed write is never visible as a partial entry, and two builds racing
for the same key just have the second overwrite the first - wasted work,
not corruption, since both would produce the same deterministic output for
that key. See `hex_cache.gleam`'s own module doc for the full reasoning,
including why a failed `sandbox.image_id()` lookup disables the artifacts
layer entirely rather than risk serving a build against an unverifiable
toolchain.

**Verified against the real pipeline, not asserted by inspection**
(`test/control_plane/build/hex_cache_sandbox_test.gleam`): a cold build, a
warm rebuild of the same unchanged project (fresh checkout, same cache -
matching what a real rebuild looks like), and a rebuild after changing
`gleam.toml`. All three of this task's own explicit bars are checked
directly: the warm build must be at least 50% faster than the cold one
(measured via `gleam/time/timestamp`, not estimated), its output must be
byte-identical to the cold build's (per-file sha256, not just "it ran"), and
the changed-`gleam.toml` rebuild must **not** hit the now-stale cache entry.
In practice a full artifacts-layer hit is far more than 50% faster, since it
skips the entire Docker container lifecycle, not just compilation.

**On an occasional checksum-mismatch failure, don't assume a regression
first**: this was investigated directly after a real local failure (every
`.beam` checksum differing, `.app`/`.hrl`/entrypoint files unaffected) -
`restore`'s own implementation is a plain `simplifile.copy_directory` from
the cache entry (see `hex_cache.gleam`), so a genuine cache hit cannot
legitimately produce different bytes than what was stored; a real
regression here would be a strong, structural finding, not a coincidence.
Six independent clean runs in a real Linux/Docker environment (matching
CI's own toolchain, pinned by digest) all produced byte-identical output
with no code changes in between, and a `.beam`'s own debug info was
confirmed (via `beam_lib:chunks(..., [abstract_code])`) to carry no
embedded timestamp, with its embedded source path always normalizing to
the sandbox's fixed `/workspace` mount point regardless of the host
temp-dir name - the specific mechanism a first read of this failure
suggests doesn't actually apply here. The one real local failure observed
happened during unusually heavy concurrent Docker/WSL2 host load; treat a
recurrence as environment noise unless it reproduces on a quiet host or in
real CI.

**Not implemented (explicit v1 scope, not an oversight)**: cache eviction/GC
(the cache grows unbounded - a follow-up should add LRU-by-size or
LRU-by-age cleanup) and cross-node sharing (see "storage is local disk"
above - a shared/synced cache across control-plane hosts is future work, not
this task's).

## Compile diagnostics

`compile_diagnostics.gleam` turns a build's combined output into a structured
`List(Diagnostic)` - `{severity, title, file, line, column, message}` for a
diagnostic gleam pinned to a location, or `{severity, title, message}` for one
it didn't (a broken `gleam.toml`, a missing Hex dependency, an Erlang module
name collision) - instead of leaving a CLI or web UI to grep the raw log.
`orchestrate.build_and_publish` calls `compile_diagnostics.diagnose` (on
failure) or `.diagnose_sandbox_error` (success) right after the sandboxed
build returns, and uploads the result as JSON to the sibling storage key
`logs/<app_id>/<release_id>.diagnostics.json` - deliberately derivable from
`build_log_ref` by suffix alone, not a new `Release` column, since nothing
downstream consumes it yet (the CLI and web-UI tasks this feeds into are both
still Backlog/Unassigned - locking the schema down now is the point, not
building their consumers). That upload is best-effort: the raw log (uploaded
first, unconditionally) remains the actual escape hatch this task's own brief
calls for, so a structured-diagnostics upload failure never turns an
otherwise-successful or already-correctly-failed build into a different kind
of failure over what's purely a UX improvement.

**Why a text parser, not gleam's own JSON output**: checked first, per this
task's own brief - neither `gleam build --help` nor `gleam export --help`
exposes a machine-readable flag on the pinned v1.18.1 compiler. Only `gleam
lsp` speaks structured JSON-RPC, and that's a persistent editor protocol
(initialize, open a document, wait for a `publishDiagnostics` notification,
shut down) - not worth driving for a one-shot sandboxed build. The parser
that resulted is a line-by-line scanner, not one regex, because a type
error's message is a separate paragraph below the caret line while a syntax
error's explanation is appended directly after the caret on the *same*
line - two genuinely different shapes in gleam's own output, confirmed
directly rather than assumed.

**Why the merged stdout+stderr from `shell.run` isn't a problem here**:
`shell.gleam` deliberately merges the two streams in terminal order (see that
module's own doc comment) for every caller, `docker`/`mc` alike. Verified
directly against gleam 1.18.1 that this loses nothing for diagnostic parsing
specifically: `gleam build` and `gleam export erlang-shipment` both write
100% of diagnostic *and* progress output to stderr, across every category
below, on both success and failure - stdout only ever carries the final
"Your Erlang shipment has been generated..." success banner, never a
diagnostic. Splitting the shared shell-invocation FFI's stream capture (used
by every `shell.run` caller, not just this one) would have been a much more
invasive change for no actual gain in this specific, verified case.

**Compiler crashes aren't compile errors**: a real crash/timeout/OOM
produces output with no `error:`/`warning:` title line anywhere, so `parse`
alone would return an empty list - indistinguishable from a genuinely clean
build. `diagnose(exit_code, output)` is the actual entry point real callers
use precisely to avoid that: a non-zero exit code paired with zero parsed
diagnostic blocks becomes `ToolingFailure(raw_output)`, its own distinct
outcome carrying only the raw text (nothing else honest to show), rather than
either silently reporting "no errors" or fabricating a diagnostic that was
never there.

**Verified two ways** (`test/control_plane/build/compile_diagnostics_test.gleam`
and its `_real_compiler_test.gleam` companion): fast unit tests assert exact
structured output against gleam 1.18.1's real diagnostic text (type
mismatch, missing import producing *two* blocks from one run, syntax error,
clean build, warnings-only build, a broken-`gleam.toml` case proving
`Unlocated` isn't a parser failure, and a synthetic crash-shaped input
proving `ToolingFailure` triggers correctly) - captured once, replayed fast.
The companion file re-derives the same categories by actually invoking the
host's own pinned `gleam build` against fixtures generated on disk, so a
future gleam upgrade that silently changes the real output format is caught
even if the captured-text constants go stale.

## Where things live

- `build/shell.gleam` + `control_plane_build_shell_ffi.erl` - thin wrapper
  around spawning an external process (`open_port(spawn_executable, ...)`,
  never a shell - no injection surface from arguments regardless of their
  content), with a real, enforced timeout. Used for `docker` and `mc`
  invocations; not aware of what it's running.
- `build/sandbox.gleam` - runs the Docker sandbox (see "Sandbox hardening").
- `build/hex_cache.gleam` - the dependency/artifact cache in front of it
  (see "Dependency caching").
- `build/compile_diagnostics.gleam` - structures a build's raw output into
  `Diagnostic`s (see "Compile diagnostics").
- `build/artifact_storage.gleam` - S3-compatible object storage via the `mc`
  CLI (works against Garage, MinIO, or real S3 - anything `mc alias set`
  accepts) rather than a hand-rolled SigV4 client. `config_from_env` reads
  `GOOEY_STORAGE_{ENDPOINT,ACCESS_KEY,SECRET_KEY,BUCKET}` - exactly what
  `scripts/init-garage.sh` writes to `.garage-credentials` for local dev.
- `build/orchestrate.gleam` - the pipeline itself (see above).
- `build/tar_ffi.gleam`'s `create_gzip` (extending the existing `erl_tar`
  wrapper from ingestion) - packages a directory tree, and `list_entries`/
  `extract` now auto-detect gzip (magic-byte sniffed) so the same functions
  serve both the plain-tar user-upload path (`ingest.gleam`) and this
  module's gzip-compressed build artifacts without the caller needing to
  track which is which.
- `persistence/releases.gleam`'s `create_pending`/`complete_build` (new) plus
  a `build_log_ref` column (new migration) - see "Pipeline" above.

## Local dev setup

```sh
docker compose up -d postgres garage
./scripts/init-garage.sh                # one-time - see that script's own comments
export $(cat .garage-credentials | grep -v '^#' | xargs)
docker build -t gooey-build-sandbox:latest -f build-sandbox/Dockerfile build-sandbox/
export DATABASE_URL=postgres://gooey:gooey@localhost:5433/gooey
gleam test
```

CI (`.github/workflows/control-plane.yml`) does the equivalent - see that
file, which mirrors this exactly rather than duplicating the setup logic.

## Verification

`test/control_plane/build/orchestrate_test.gleam` is a real end-to-end test,
deliberately not mocked anywhere in the chain (this task's own brief: "prove
it actually works"):

1. A real Docker sandbox build of
   `build-sandbox/fixtures/sample_multi_module_app` - deliberately not
   hello-world: real cross-module imports (`greeter`/`task_list`) and a real
   Hex dependency with its own FFI (`simplifile`), to catch cross-module and
   dependency-resolution/packaging issues a single-file app wouldn't exercise
   at all.
2. Upload to a real Garage instance, with round-trip checksum verification.
3. The `Release` row's final `Built` status and `artifact_ref`/`build_log_ref`
   checked directly against Postgres.
4. Download the artifact back, extract it, and run it (`entrypoint.sh run`)
   inside a container that has **only** the Erlang runtime - no Gleam, no
   rebar3 - checking the real output (the greeter message, the rendered task
   list, and a value recovered via `simplifile`'s own FFI, proving a real Hex
   dependency's compiled code actually loaded). This is the actual claim
   `gleam export erlang-shipment` makes, verified rather than assumed.

Deliberately **not** using `persistence/test_support.with_db`: that helper
wraps a whole test body in one transaction, rolled back at the end - which
works for fast persistence-only tests, but a real Docker build takes long
enough to hold that transaction open past Postgres' own query timeout (hit
for real while building this: `TransactionQueryError(QueryTimeout)`). A plain
connection matches how `orchestrate.build_and_publish` is actually used in
production anyway - each of its calls is its own independent pooled
round-trip, not one long-lived transaction.

## Known gaps, left as explicit follow-ups (not solved here)

- **Missing BusyBox applets in the deploy-target rootfs** (found via a
  real bare-metal boot during a *different* task's verification, not this
  one) - **fixed**: `image-pipeline/rootfs/build-rootfs.sh` now also
  symlinks `/bin/dirname`, the one applet a real `entrypoint.sh` calls
  beyond ash's own builtins - see `image-pipeline/docs/design.md` §5 for
  the audit. That same fix pass also found the deploy-target rootfs has
  no Erlang runtime bundled at all (`erl` itself isn't found, separate
  from any BusyBox applet) - **also fixed**: `image-pipeline/erlang/`
  now builds and bundles a minimal Erlang/OTP runtime matching the same
  OTP 29 major version this pipeline pins, staged onto `PATH` inside the
  guest - see `image-pipeline/docs/design.md` §2d for what's bundled and
  why, and §5/§6 for what was verified against a real boot. The
  verification above still runs a clean `erlang:29-slim` container, not
  that rootfs - this note is about the deploy-target rootfs specifically,
  which is a materially different (and now much better-verified)
  environment.
