# Writing hot-upgradable processes

A hot upgrade swaps code under live processes. Connections survive only
if every long-lived process can move from the old state to the new one.

## State: append-only, versioned

- Keep a version tag in the state (`{state, Vsn, ...}`).
- Only append fields. Never reorder or retype existing ones; Gleam tuple
  shapes are positional.
- Don't keep closures (`fun`s) in state: they reference the old module
  and block `soft_purge`.

## `code_change(OldVsn, State, Extra)`

Both clauses live in the **new** version's module:

```erlang
%% upgrade: fill defaults for new fields
code_change(_OldVsn, {state, 1, Sock, N, Buf}, _) -> {ok, {state, 2, Sock, N, Buf, <<>>}};
%% downgrade (rollback): back to the previous version's shape
code_change({down, _}, {state, 2, Sock, N, Buf, _}, _) -> {ok, {state, 1, Sock, N, Buf}}.
```

- Write both directions. A rollback runs the `{down, _}` clause in the
  *newer* code - the version being rolled back, which is the only one
  that knows both shapes - before the older code is loaded back. That is
  OTP's own downgrade order, and the agent uses it for the processes it
  migrates itself too.
- Match on the state's version tag, so a repeated upgrade or rollback of
  an already-converted state is a no-op.
- Test both directions in a unit test with real state values.
- Non-gen_server modules export `system_code_change/4` so diffing marks
  them `{advanced, Extra}`.

## Processes

- Use `gen_server`/`proc_lib` processes that answer `sys` messages. A
  process that ignores system messages can't be suspended and aborts the
  upgrade.
- Avoid local recursive calls in a `receive` loop; use a fully qualified
  `?MODULE:loop(State)` so the loop picks up new code. The diff warns on
  `LocalLoop` functions.
- Register connection processes so the gate can find them, and expose
  `{Module, Function}` for `connections` (a list of pids) and `health`
  (`ok | {error, Reason}`) in the gate config.

## Automatic rollback

A new release is only made permanent after a soak window (60s by
default). It is rolled back on its own if, during that window, the app
stops, a supervisor gives up or children restart in a loop, the `health`
function fails (or doesn't answer) several times in a row, or connection
processes die. A short grace period at the start lets the new code warm
up. The rollback restores code and in-VM process state only:

- Database migrations, files the new code wrote, and messages already
  sent to other nodes stay as they are. Make those changes backward
  compatible, or ship them in a separate release.
- If an upgrade crashes inside `code_change`, OTP restarts the node on
  the previous release: in-memory state is lost.
- A release that was rolled back is not retried automatically.

## Constraints

- NIFs and port drivers force a cold deploy (blocked at diff time).
- Keep the suspend window shorter than client heartbeat timeouts. The
  agent reports `suspended ms=...` in its events.
- Any process that dies abnormally, or any error-level log event, during
  the health window rolls the upgrade back.
