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

```erlang
%% upgrade: fill defaults for new fields
code_change(1, {state, 1, Sock, N, Buf}, _) -> {ok, {state, 2, Sock, N, Buf, <<>>}};
%% downgrade: truncate, reset the version tag
code_change({down, 2}, {state, 2, Sock, N, Buf, _}, _) -> {ok, {state, 1, Sock, N, Buf}}.
```

- Write both directions. Rollback runs the `{down, Vsn}` clause, in the
  older code.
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

## Constraints

- NIFs and port drivers force a cold deploy (blocked at diff time).
- Keep the suspend window shorter than client heartbeat timeouts. The
  agent reports `suspended ms=...` in its events.
- Any process that dies abnormally, or any error-level log event, during
  the health window rolls the upgrade back.
