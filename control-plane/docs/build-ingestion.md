# Gleam project ingestion and `gleam.toml` parsing

Status: **implemented**. This documents `src/control_plane/build/` (the
`ingest`, `tar_ffi`, `manifest`, and `project` modules) and the decisions
the task brief explicitly asked to be made and flagged rather than
guessed.

## 1. Shape

```
ingest.extract(archive, work_dir)          <- tar bytes in, files on disk out
  |
  |-- tar_ffi.list_entries(archive)         list without touching disk
  |-- ingest.validate_entries(entries)      pure - the actual safety gate
  |-- tar_ffi.extract(archive, work_dir)    only reached if validation passed
        |
        control_plane_build_tar_ffi.erl     thin wrapper around erl_tar

project.validate(root_dir)                 <- a directory in, a typed descriptor out
  |
  |-- manifest.parse(gleam_toml_content)    tom-based TOML parsing
  |-- simplifile checks for src/ and the entrypoint module
```

`ingest` and `project` don't depend on each other. `project.validate`
takes a plain directory path - it doesn't care whether that directory
came from `ingest.extract` or is a fixture on disk in a test. This is
deliberate: see §4.

## 2. Decisions the task brief asked to be made explicitly

### 2a. Input contract: plain, uncompressed tar bytes

No task in this repo yet covers "receive a pushed project over the
wire" (`control_plane/api.gleam` is still a placeholder - see its own
module comment). Rather than build a transport that doesn't have a
design yet, `ingest.extract` takes a `BitArray` of **plain POSIX tar**
data - not gzipped, not any other wrapper.

`git archive --format=tar` produces exactly this, which is a natural
fit for "a pushed Gleam project" and needs no compression library on
either end. If a transport wants to gzip it over the wire (e.g. HTTP
`Content-Encoding: gzip`), undoing that is the transport's job before
calling `extract` - not this module's. Passing compressed bytes here
surfaces as `CorruptArchive` (erl_tar fails to parse gzip bytes as a
raw tar structure), which is the correct behavior for "you gave this
the wrong kind of bytes," not a bug.

### 2b. Zip-slip / path traversal: rejected by listing before extracting

The input is fully attacker-controlled. `ingest.extract` never lets
`erl_tar:extract` touch a byte until `tar_ffi.list_entries` has listed
every entry (name, type, size - no filesystem writes yet) and
`ingest.validate_entries` has approved all of them. A single unsafe
entry anywhere in the archive rejects the whole archive - verified for
real in `ingest_extract_test.gleam`: a path-traversal entry alongside
an otherwise-valid `gleam.toml` results in *nothing* being written to
the work directory, not just the bad file being skipped.

Rejected, specifically:

- Absolute paths (`/etc/passwd`) - POSIX and, defensively, Windows-style
  (`C:\...`) even though extraction only ever targets a POSIX
  filesystem in production - the archive is attacker-controlled and
  this costs nothing to check.
- Any path with a `..` segment, anywhere in the path (not just a
  leading `../`).
- Empty path segments (`foo//bar`) - distinguished from a legitimate
  trailing `/` on directory entries, which tar archives conventionally
  use and which is *not* a problem (see `ingest.gleam`'s own comment on
  this - a real bug caught by a real test before it shipped).
- Paths nested deeper than `ingest.max_path_depth` (32 segments) - a
  resource-exhaustion angle on directory entries specifically.

### 2c. Symlinks (and hard links, devices, FIFOs, ...): rejected outright

Never followed, never extracted, never reinterpreted. This module has
no legitimate use for a symlink in a pushed source project, and a
symlink is itself a path-traversal vector (a link that resolves
outside the work directory, planted by the archive itself). `tar_ffi`
classifies every entry as `Regular | Directory | Symlink | Other`
(everything else `erl_tar` doesn't call a plain file or directory);
`ingest.validate_entries` rejects anything that isn't `Regular` or
`Directory`.

This couldn't be tested through a real tar archive: `erl_tar` only
ever stores a *real* filesystem symlink, and creating one is exactly
the Windows-symlink-needs-Developer-Mode problem this repo has already
hit once (see `image-pipeline/docs/design.md`). Instead,
`ingest.validate_entries` is a pure function taking an already-listed
entry set - `[#(name, type, size), ...]` - specifically so a symlink
case can be tested by constructing that list directly in Gleam, no
real archive needed. The FFI-touching tests in
`ingest_extract_test.gleam` cover the cases that *can* be built as real
tar bytes (path traversal, absolute paths, a corrupt/non-tar input);
the pure tests in `ingest_test.gleam` cover the rest, symlinks
included.

### 2d. Resource limits, checked against the listing before any write

`ingest.max_files` (5000) and `ingest.max_total_bytes` (100MB) are
checked against what `list_entries` reports, before `extract` runs -
generous for a Gleam source project (code plus a handful of small
manifests), not for arbitrary uploads.

### 2e. `gleam.toml` only, never `manifest.toml`

Gleam has both: `gleam.toml` is the human-authored manifest this module
parses; `manifest.toml` is the *resolved* lockfile (exact versions Hex
resolution picked) - a different file with a different job, out of
scope here entirely. Nothing in `manifest.gleam` reads or writes
`manifest.toml`.

### 2f. Dependency version constraints: captured as data, not interpreted

Gleam's version requirements aren't plain semver (e.g.
`">= 1.0.0 and < 2.0.0"`), and a dependency can be path- or
git-sourced instead of a Hex version at all. `manifest.Requirement`
captures *which shape* a dependency entry is
(`Version(constraint) | Path(path) | Git(url, ref) | Unrecognised`)
without parsing or validating the constraint syntax itself - that's
"Implement Hex dependency caching layer"'s job, once it exists.
`Unrecognised` (an unusual TOML shape under a dependency key) doesn't
fail the whole manifest - whatever eventually tries to resolve it can
reject it then, with more context than this module has.

### 2g. `javascript`-target projects: no special-cased structure

The task brief flags this as a risk to check, not assume away: a
`javascript`-target project's `gleam.toml` shape and entrypoint
convention (`src/<name>.gleam`) are identical to an `erlang`-target
one's. Only the *compiled output* differs (`.erl` vs `.mjs`), which is
downstream of this module entirely (the not-yet-built build-
orchestration task's concern). `project.validate` and `manifest.parse`
apply the same checks regardless of `target`.

### 2h. Validation collects every problem, not just the first

Per the task brief's own preference: a caller surfacing this to
whoever pushed the project can report everything wrong at once,
instead of a fix-one-resubmit-find-the-next-one loop.
`ingest.validate_entries` and `project.validate` both return
`Error(List(_))`, not a single error, and both continue checking
independent conditions after finding one problem - verified directly
(`multiple_problems_are_all_collected_test`, both files). The one
exception: `project.validate` doesn't try to check `src/`/the
entrypoint when the manifest itself is missing or invalid, since every
later check depends on knowing the project's name - there's nothing
meaningful left to collect once that's failed.

## 3. Error taxonomy

Two separate closed sets, one per module, deliberately not merged into
one giant error type - archive-level problems (`ingest.IngestError`)
and project-structure problems (`project.ValidationError`) are
different concerns surfaced at different points in the pipeline:

```gleam
pub type IngestError {
  UnsafeEntry(name: String, reason: String)
  TooManyFiles(limit: Int, actual: Int)
  TooLarge(limit_bytes: Int, actual_bytes: Int)
  CorruptArchive(reason: String)
}

pub type ManifestError {
  InvalidToml(reason: String)
  MissingField(field: String)
  UnsupportedTarget(value: String)
}

pub type ValidationError {
  MissingManifest
  ManifestInvalid(error: ManifestError)
  MissingSrcDir
  MissingEntrypoint(expected: String)
}
```

Flagged for whoever picks up "Implement clear compile-error surfacing
in build logs" (still Backlog, per the task brief): these three types
are what exists today to build a shared error-presentation story on top
of, not a promise that their shape is final.

## 4. What's deliberately out of scope here

- **Persisting the parsed project descriptor.** `docs/data-model.md`'s
  `Release` already has a place for a built artifact reference
  (`artifact_ref`) once a build actually happens - creating or updating
  that row is "Implement erlang-shipment build orchestration"'s job
  (still Backlog), not this task's. `project.validate` returns a
  `ProjectDescriptor` and stops; nothing here touches `pog` or the
  persistence layer.
- **Wiring into `build.gleam`'s supervised actor.** `build.gleam`
  remains the placeholder it already was - there's no real caller for
  `project.validate`/`ingest.extract` yet (no transport delivers a
  pushed project, and no orchestration task consumes the result), so
  wiring this into the actor's message handling now would be
  connecting two ends that don't exist. That's integration work for
  whichever of the build-orchestration or transport tasks lands first.
- **Actually compiling anything.** This is a parsing/validation module,
  not a `gleam build` wrapper - see the task brief's own framing.

## 5. Verification

Real, not aspirational - this environment has a working local
Gleam/Erlang toolchain (Windows Developer Mode was enabled specifically
to unblock this, since `gleam build` needs symlinks Windows blocks
without it), so every test below was actually run, not just written
for CI to discover problems in:

- `ingest_test.gleam` (14 tests): `validate_entries` against hand-built
  entry lists - path traversal (leading and mid-path), absolute paths
  (POSIX and Windows-style), symlinks, other non-regular types, the
  directory-trailing-slash-isn't-a-double-slash distinction, deep
  nesting, file-count and total-size limits, and that multiple
  independent problems are all collected together.
- `ingest_extract_test.gleam` (4 tests): the real FFI path end to end -
  `test_tar_builder.create` (a test-only wrapper around `erl_tar:create`
  itself, not hand-rolled bytes) builds genuine tar archives; a valid
  one extracts and its file contents are read back and checked; a
  path-traversal archive is rejected with *nothing* written to the work
  directory; an absolute-path archive is rejected; non-tar bytes
  produce `CorruptArchive`.
- `manifest_test.gleam` (11 tests): full manifest parsing, target
  defaulting to `erlang` when absent, `javascript` recognised,
  unsupported target rejected, missing `name` rejected, invalid TOML
  syntax rejected, both problems collected together, and all three
  dependency shapes (version constraint, path, git-with-ref,
  git-without-ref).
- `project_test.gleam` (7 tests): one fixture directory per case, per
  the task brief's own ask -
  `test/control_plane/build/fixtures/{valid,malformed_toml,
  missing_required_field,missing_manifest,missing_src,
  entrypoint_mismatch,unsupported_target}/` - plus a nonexistent root
  directory (treated the same as a missing manifest, not a distinct
  error case).

36 new tests, all passing locally. The pre-existing clustering-test
failures in this environment (real distributed-Erlang connectivity
needing `epmd`, unrelated to this task) are unchanged before and after.

## 6. Dependencies and follow-ups

- **Depends on** (per the task brief): "Scaffold Gooey control-plane
  Gleam/OTP project" and "Implement control-plane persistence layer" -
  both Done, and this task didn't end up needing the persistence layer
  at all (see §4).
- **New direct dependencies added**: `tom` (TOML parsing), `simplifile`
  and `filepath` (filesystem/path handling) - all three were already
  resolved transitively (via `squirrel`/`cigogne`), so adding them as
  direct dependencies pinned no new versions, just made them
  importable.
- **Blocks**: "Implement erlang-shipment build orchestration" (needs
  `project.validate`'s output as its input), "Implement Hex dependency
  caching layer" (consumes `manifest.Requirement`), "Implement clear
  compile-error surfacing in build logs" (a candidate to reuse/extend
  §3's error shapes).
- **Concrete gap, not vague**: there's still no transport that actually
  delivers a pushed project's tar bytes to `ingest.extract` - see §2a.
  Whoever builds that (not scoped to any task in this list yet) is the
  actual caller this module has been waiting for.
