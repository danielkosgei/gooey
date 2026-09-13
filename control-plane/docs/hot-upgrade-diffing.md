# Release-to-release code diffing for hot upgrades

`control_plane/hotupgrade.gleam` (and its `hotupgrade/` submodules) compare
two `gleam export erlang-shipment` builds of the same project and produce
everything OTP's hot-upgrade mechanism needs to move a running release from
one to the other: a `.appup` per changed application, a combined `relup`
(via the real `systools:make_relup/4`), and a `Report` naming exactly what
changed - or, if anything can't be safely hot-upgraded, refusing to produce
a relup at all and saying precisely why.

**This is the analysis/generation layer only.** It never performs an
upgrade - that's the separate, still-Backlog "hot code upgrade deploy
strategy" task, which consumes this module's `Report`/`relup` output. The
schema documented here (`Report`, `AppReport`, `ModuleDiff`, `BlockReason`)
is that task's own contract with this one.

## The bias this whole module is built around

Straight from the task brief: **false negatives are cheap, false positives
are expensive.** Blocking a hot upgrade that would actually have been fine
just costs a cold redeploy. Approving one that wasn't actually safe can take
down live connections. Every classification in `module_diff.gleam` reflects
that - anything that isn't confidently one of the small set of provably-safe
shapes ends in `Blocked`, not a guess.

## Pipeline

1. **List apps** in both shipments (`hotupgrade.list_shipment_apps`) - one
   top-level subdirectory per app, exactly what `gleam export
   erlang-shipment` produces (verified directly against a real shipment,
   including a multi-app one with real Hex dependencies - each dependency
   gets its own app directory, not folded into the project's own).
2. **Per app**, added/removed/unchanged/changed (`hotupgrade.diff_one_app`).
   "Unchanged" is derived from the module-level diff, not a vsn-string
   shortcut - an app whose declared version didn't change but whose code
   did would otherwise slip through.
3. **Per module** within a changed app (`module_diff.classify`):
   - `beam_lib:md5/1` first - byte-identical means `Unchanged`, no further
     analysis.
   - Otherwise, `-behaviour(X)` attributes decide the rest: `supervisor`
     anywhere (old or new) is `Blocked(SupervisorChanged)`, no exceptions -
     the task brief's own "named trap," hard-blocked rather than analyzed
     further. A behaviour set that changed at all (gained/lost/swapped) is
     `Blocked(BehaviourChanged)`. A `gen_server`/`gen_statem` needs
     `code_change/3` exported in the new version, or it's
     `Blocked(MissingCodeChange)` - Gleam records compile to plain tuples
     with no runtime type tag, so a field added/removed/reordered is
     invisible in a Gleam-level diff and only catchable this way (the task
     brief's own "load-bearing, not a nice-to-have" check).
   - Everything else changed is a plain `LoadModule` (`{load_module, Mod}`)
     - covers both "pure function body change" and "a function was
       added/removed within a module that itself isn't new."
   - A module present only on one side is `AddModule`/`DeleteModule`.
   - A module that calls `ets:new`/`persistent_term:put`/`persistent_term:
     erase` gets an `OwnsExternalState` warning attached regardless of its
     action - `code_change/3` only ever sees the `State` term it's handed,
     never ETS/persistent_term state a module owns on the side, so a
     "trivial" reload can still be higher-risk than it looks.
4. **Any `Blocked` anywhere** stops the whole release from being treated as
   upgradable - `Verdict.RequiresColdDeploy`, carrying every `{app, module,
   reason}` found (not just the first), and **no `.appup`/`relup` is ever
   generated** for a blocked release. This is the literal behavior the task
   brief asks for ("the tool refuses to produce a relup"), not just report
   text.
5. **Otherwise** (`hotupgrade.generate_relup`): write a `.appup` per changed
   app into a scratch copy of the new shipment, synthesize `.rel` files for
   both versions, and call the real `systools:make_relup/4`.

## Two real gaps found the hard way, not assumed

- **`gleam export erlang-shipment` produces no `.rel` file at all** -
  confirmed directly against a real shipment. `systools:make_relup`
  requires one for each side, so `rel_file.gleam` synthesizes both:
  `{release, {Name, Vsn}, {erts, ErtsVsn}, [{App, AppVsn}, ...]}`, with
  every project/dependency app from the shipment plus `kernel`/`stdlib`/
  `sasl`. Confirmed directly, not assumed: `systools:make_relup` resolves
  `kernel`/`stdlib`/`sasl` automatically from whatever OTP installation is
  actually running it, with no explicit `path` entry needed for any of the
  three - and their versions in the synthesized `.rel` are read from that
  same running system (`beam_analysis`'s `otp_app_version`), never
  hardcoded, so a `.rel` never claims a version this specific run of the
  tool doesn't actually have.
- **`systools:make_relup` refuses to run at all unless a `.appup` for the
  new version's app already exists on disk before it's called** - confirmed
  directly (the literal failure is "Could not open file .../App.appup").
  This is why `appup.gleam` runs *before* `relup.gleam`, not the other way
  round, and why the new shipment gets copied to scratch space first rather
  than writing the generated `.appup` into the caller's own shipment
  directory.

`systools:make_relup`'s `path` option, once those two pieces are in place,
turned out **not** to care about the conventional `App-Vsn/ebin` directory
naming at all (confirmed by testing both ways) - it resolves each app's
version from the `.app` file's own `vsn` field, so `hotupgrade.gleam` points
`path` straight at `gleam export erlang-shipment`'s own `<app>/ebin`
directories (old and new both), no directory-renaming step needed.

## Position-independent function comparison

Gleam's compiler embeds full abstract code in every `.beam` it produces by
default (confirmed directly, not assumed - a real compiled `.beam`'s
`abstract_code` chunk has the complete AST, line/column info included).
`beam_analysis.function_sources` pretty-prints each function's abstract
form back to canonical source text via `erl_prettypr`/`erl_syntax` rather
than comparing the raw abstract terms - the printed text has no line/column
numbers left in it, so two functions that only moved (recompiled at a
different position, unrelated code changed elsewhere in the file) compare
equal instead of looking like a change for no real reason.

## Deliberately out of scope (this task's, not this module's job)

- **Performing the upgrade** (`release_handler:install_release/1`, driving
  a live node) - the separate "hot code upgrade deploy strategy" task.
- **Bin-packing/skip-version upgrades** (N-2 straight to N) - the task
  brief's own explicit non-goal; `systools`'s own relup format only reasons
  about two versions at a time, and nothing here tries to work around that.
- **A specific `Extra` value for `{update, Mod, {advanced, Extra}}`** -
  always `[]`, a placeholder. This module has no way to know what a given
  `code_change/3` actually expects as its third argument; a caller whose
  `code_change/3` depends on a specific `Extra` shape needs to hand-edit the
  generated `.appup`.

## Verification

`test/control_plane/hotupgrade_test.gleam` - real, not simulated: every
fixture is a small hand-written **plain Erlang** OTP application (not
Gleam - `gleam_otp`'s own actor is a custom process loop, not literally the
`gen_server`/`supervisor` behaviours this task's brief is written in terms
of, confirmed directly by reading that module's source), compiled fresh via
the real `erlc` into a real shipment-shaped directory for each test, then
diffed and (where expected) run through the real `systools:make_relup`:

- **Trivial** (a pure function body change): `Upgradable`, a real `relup`
  written to disk, `LoadModule` for the changed module.
- **Breaking** (a `gen_server`'s state tuple gains a field, no
  `code_change/3`): `RequiresColdDeploy`, naming the exact app/module/
  reason, and **no `relup` file is ever written** - checked directly (`Ok(False)` from
  `simplifile.is_file`), not just inferred from the report.
- **The same state change, but with a real `code_change/3`**: `Upgradable`,
  `UpdateAdvanced` - proving the tool doesn't also block changes it should
  approve (the false-positive side of the same risk the breaking-change
  fixture covers from the other direction).
- **Supervisor child-spec change**: `RequiresColdDeploy` with
  `SupervisorChanged` - the other named trap, its own fixture per the task
  brief's own suggestion.
- **No BEAM-level change at all**: reported `AppUnchanged`, still
  `Upgradable`.

A real bug surfaced by these fixtures during development, not just design
review: the FFI's `write_appup`/`write_rel_file`/`make_relup`/
`otp_app_version` initially returned the bare Erlang atoms `ok`/`error`
where the Gleam side declared `Result(Nil, String)`/`Result(String, Nil)` -
Gleam's `Ok`/`Error` constructors always compile to 2-element tuples
(`{ok, Value}`/`{error, Reason}`), never a bare atom, so every "upgradable"
fixture crashed with a raw `CaseClause(Ok)` the first time these tests
actually ran. Fixed by returning `{ok, nil}`/`{error, Reason}` throughout -
a concrete illustration of why these fixtures need to run the real
`systools`/`beam_lib` calls, not a hand-written stand-in that would have
happened to use the shape the Gleam side expected.

## Where things live

- `src/control_plane/hotupgrade.gleam` - the orchestration (`diff_releases`).
- `src/control_plane/hotupgrade/module_diff.gleam` - the classification
  logic (pure, no I/O).
- `src/control_plane/hotupgrade/beam_analysis.gleam` +
  `control_plane_hotupgrade_beam_ffi.erl` - typed reads of `.app`/`.beam`
  files (`beam_lib`, `file:consult`, `erl_prettypr`).
- `src/control_plane/hotupgrade/appup.gleam` - `.appup` generation.
- `src/control_plane/hotupgrade/rel_file.gleam` - `.rel` synthesis.
- `src/control_plane/hotupgrade/relup.gleam` - the `systools:make_relup/4`
  wrapper and runtime version lookups.
