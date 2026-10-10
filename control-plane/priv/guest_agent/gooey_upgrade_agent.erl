%% Runs *inside* the same BEAM node as a deployed release - not
%% control-plane's own node. `control_plane/hot_upgrade.gleam` compiles
%% this file (plain `erlc`, zero deps beyond OTP stdlib: gen_tcp,
%% erl_tar, release_handler, application) and stages it into *every*
%% release's own shipment, at `gooey_agent/ebin/` alongside the
%% tenant's own `<app>/ebin` directories - see `stage_guest_agent/1`'s
%% own doc comment for why that specific path rides along on
%% entrypoint.sh's existing `-pa "$BASE"/*/ebin` glob for free, with
%% the sole entrypoint.sh edit being prepending
%% `gooey_upgrade_agent:start(), ` to its `-eval` argument (also done
%% by `stage_guest_agent/1`).
%%
%% Listens on a fixed TCP port (`?PORT`) reachable at the guest's own
%% point-to-point IP - node-agent's `network::tap_addresses` (see
%% node-agent/src/network.rs) already puts node-agent on the same local
%% link as every VM it starts, no WireGuard mesh routing needed, since
%% node-agent and the VM always share one host - for a single, simple,
%% line-based protocol node-agent (plain Rust, never joins distributed
%% Erlang - see node-agent/docs/design.md §1a) can drive without any
%% Erlang-aware client:
%%
%%   HOTUPGRADE <name> <current_vsn> <new_vsn> <package_len>\n
%%   <package_len bytes: a gzip tar - start.{rel,boot,script}, relup, apps/<app>-<vsn>/ebin/*>
%%
%% and replies with zero or more progress lines, one per step of the
%% connection-draining gate (see `gooey_upgrade_gate`), then exactly one
%% final line:
%%
%%   EVENT <phase> <detail>\n       (repeated)
%%   OK <new_vsn>\n                 made permanent
%%   ROLLEDBACK <reasons>\n         health gate failed, old release restored
%%   FAILED <reason>\n              refused or failed; newlines flattened
%%
%% Two more requests, for the control plane's automatic rollback:
%%
%%   DOWNGRADE <name> <current_vsn> <target_vsn>\n
%%     Roll an upgrade that was already made permanent back to
%%     `target_vsn` (a multi-node rollout halted on a later node): the same
%%     rollback path as a failed soak window, then `make_permanent` of the
%%     target. Same reply shape; `OK <target_vsn>` on success.
%%   STATUS\n
%%     One line: `STATUS current=<vsn> permanent=<vsn> busy=<bool>
%%     last=<target>:<outcome>` - what `release_handler` (or, before it
%%     has started, the RELEASES file) says, whether an upgrade is running
%%     right now, and how the last one ended (`in_progress` if it never
%%     finished - the node went away mid-upgrade). How the control plane
%%     reconciles after losing track of an attempt.
%%
%% Only one HOTUPGRADE/DOWNGRADE runs at a time (`FAILED busy`), and a
%% HOTUPGRADE to a release that is already permanent answers `OK` without
%% doing anything again.
%%
%% This node was never booted via `-boot` (entrypoint.sh just does
%% `erl -pa ... -eval ... -noshell` - see build-rootfs.sh), so
%% `release_handler` has no idea a "current release" exists at all
%% until told - `ensure_release_handler_ready/3` bootstraps that
%% registration from the live node's own `application:which_applications/0`
%% via `release_handler:create_RELEASES/4`, the exact primitive OTP
%% documents for "I started the node some other way but want
%% release_handler to work anyway." Everything after that - unpacking,
%% installing, making permanent - is a real, unmodified
%% `release_handler` call; `install_release/2` is what actually
%% performs the hot code swap (`code:load_binary`/`sys:change_code`,
%% driven by the `relup` instructions), and its own built-in
%% revert-on-failed-install behaviour is what gives this the "abort and
%% revert to the old release" safety net the task brief asks for, with
%% no extra logic needed here.
%%
%% **Four things confirmed only by running real `release_handler` code
%% against a real node, not assumed from the docs - see
%% docs/hot-upgrade-deploy.md for the full story - each one a real bug
%% in an earlier version of this file until it was fixed**:
%%
%%   1. `release_handler`'s own gen_server determines "what's the
%%      current permanent release" by reading the `RELEASES` file
%%      *once*, at its own startup - not from whatever arguments
%%      `create_RELEASES/4` happens to be called with later, and not
%%      re-read on demand. See `ensure_release_handler_ready/3`'s own
%%      doc comment for the full story and why `start/0` deliberately
%%      does *not* start `sasl` itself.
%%   2. `create_RELEASES/4` and `set_unpacked/2` both *unconditionally*
%%      append `App-Vsn` to whatever `Dir` their `AppDirs` entries
%%      give - the `Dir` they want is the *parent* of `App-Vsn/ebin`,
%%      not the app's own directory. Fine for a real OTP app (`kernel`/
%%      `stdlib`/`sasl` already live at `.../lib/App-Vsn`, so their own
%%      parent is exactly right) but wrong for gleam's own shipment
%%      layout (`<app>/ebin`, no `-Vsn` suffix at all) - `current_app_dir/2`
%%      works around this for the *current* release by copying such an
%%      app's real ebin into a conventionally-named directory once
%%      (not a symlink: this file also runs, and is tested, on a
%%      Windows dev sandbox where an unprivileged symlink isn't a safe
%%      assumption - Linux, this agent's real deployment target, would
%%      have been fine either way). The *new* release doesn't need this
%%      workaround at all: `hot_upgrade.gleam`'s own packaging already
%%      lays every app out as `apps/<app>-<vsn>/ebin`, the convention
%%      `set_unpacked` wants directly.
%%   3. `install_release/2` looks for `relup` at
%%      `<releases_dir>/<NewVsn>/relup` - confirmed by reading
%%      `release_handler`'s own decompiled `do_get_rh_script/4`
%%      (`beam_lib:chunks(code:which(release_handler), [abstract_code])`
%%      plus `erl_prettypr`, the same technique `hotupgrade.gleam`'s own
%%      `beam_analysis.erl` uses): it first tries `RelDir/ToVsn/relup`
%%      as an upgrade-shaped relup (`{ToVsn, UpFromList, _}` - exactly
%%      what `systools:make_relup` produces), and only falls back to
%%      `RelDir/CurrentVsn/relup` as a *downgrade*-shaped one
%%      (`{CurrentVsn, _, DownToList}`) if the first isn't found -
%%      copying a real, `systools`-generated (upgrade-shaped) relup to
%%      the *current* version's directory instead throws
%%      `{bad_relup_file, _}`, a real failure this file hit for real
%%      before landing on this fix, not a hypothetical one.
-module(gooey_upgrade_agent).
-export([start/0, port/0]).

-define(DEFAULT_PORT, 4499).

%% node-agent always dials the fixed default; the env override exists so
%% several test guests can run side by side without colliding on a port.
port() ->
    case os:getenv("GOOEY_UPGRADE_AGENT_PORT") of
        false -> ?DEFAULT_PORT;
        P -> list_to_integer(P)
    end.

%% Idempotent-ish: safe to call once at boot. Returns `{ok, Pid}` of the
%% accept-loop process (unsupervised - a crash here just means no
%% further hot upgrades land until the next deploy, not a reason to
%% take the tenant release down with it). Deliberately does **not**
%% start `sasl` here - see `ensure_release_handler_ready/3`'s own doc
%% comment for why that has to wait for the first hot-upgrade request.
start() ->
    Pid = spawn(fun listen/0),
    catch unregister(?MODULE),
    register(?MODULE, Pid),
    {ok, Pid}.

listen() ->
    case gen_tcp:listen(port(), [binary, {packet, line}, {active, false}, {reuseaddr, true}]) of
        {ok, Socket} -> accept_loop(Socket);
        {error, Reason} ->
            error_logger:error_msg("gooey_upgrade_agent: listen failed: ~p~n", [Reason])
    end.

accept_loop(Socket) ->
    case gen_tcp:accept(Socket) of
        {ok, Conn} ->
            spawn(fun() -> handle(Conn) end),
            accept_loop(Socket);
        {error, _Reason} ->
            accept_loop(Socket)
    end.

handle(Conn) ->
    Reply = case gen_tcp:recv(Conn, 0) of
        {ok, HeaderLine} ->
            case parse_header(HeaderLine) of
                status ->
                    {status, status_line()};
                {ok, Name, CurrentVsn, NewVsn, PackageLen} ->
                    inet:setopts(Conn, [{packet, raw}]),
                    case gen_tcp:recv(Conn, PackageLen) of
                        {ok, PackageBytes} ->
                            exclusively(NewVsn, fun() ->
                                do_upgrade(Conn, Name, CurrentVsn, NewVsn, PackageBytes)
                            end);
                        {error, RecvReason} ->
                            {failed, {recv_package_failed, RecvReason}}
                    end;
                {downgrade, Name, CurrentVsn, TargetVsn} ->
                    exclusively(TargetVsn, fun() ->
                        do_downgrade(Conn, Name, CurrentVsn, TargetVsn)
                    end);
                {error, ParseReason} ->
                    {failed, ParseReason}
            end;
        {error, RecvReason} ->
            {failed, {recv_header_failed, RecvReason}}
    end,
    send_reply(Conn, Reply),
    gen_tcp:close(Conn),
    stop_node_if_needed(Reply).

%% The in-place rollback failed: the node's code is in an unknown state,
%% but the old release is still the permanent one. Stopping the node
%% gets it back there - the VM exits, and control-plane restarts the
%% instance on its release's image (`deploy.restart_instance`), which is
%% the old one, since the upgrade never became permanent. Only after the
%% reply has gone out, so the control plane knows to expect it.
stop_node_if_needed({failed, {needs_restart, _}}) ->
    timer:sleep(200),
    erlang:halt(1);
stop_node_if_needed(_) ->
    ok.

%% `<name> <current_vsn> <new_vsn> <package_len>` - space-separated,
%% deliberately not JSON: node-agent (the only client) is plain Rust
%% with no JSON dependency of its own reason to add just for this, and
%% every field here is already whitespace-free (a release name/version
%% string, an integer).
parse_header(Line) ->
    Trimmed = string:trim(binary_to_list(Line)),
    case string:split(Trimmed, " ", all) of
        ["HOTUPGRADE", Name, CurrentVsn, NewVsn, LenStr] ->
            case string:to_integer(LenStr) of
                {Len, []} when Len >= 0 -> {ok, Name, CurrentVsn, NewVsn, Len};
                _ -> {error, bad_package_length}
            end;
        ["DOWNGRADE", Name, CurrentVsn, TargetVsn] -> {downgrade, Name, CurrentVsn, TargetVsn};
        ["STATUS"] -> status;
        _ -> {error, malformed_header}
    end.

%% One upgrade or downgrade at a time per node (the registered name is
%% the lock - released when this connection's process exits, however it
%% exits), with its outcome recorded for `STATUS` - `in_progress` first,
%% so an attempt the node never finished reads as exactly that.
exclusively(TargetVsn, Fun) ->
    try register(gooey_upgrade_in_progress, self()) of
        true ->
            record_outcome(TargetVsn, in_progress),
            Result = try Fun() catch Class:Reason:Stack -> {failed, {Class, Reason, Stack}} end,
            catch_all(fun() -> record_outcome(TargetVsn, outcome_of(Result)) end),
            Result
    catch
        error:badarg -> {failed, busy}
    end.

outcome_of({already_replied, Result}) -> outcome_of(Result);
outcome_of({ok, _}) -> permanent;
outcome_of({rolled_back, _}) -> rolled_back;
outcome_of({failed, _}) -> failed.

record_outcome(TargetVsn, Outcome) ->
    Path = filename:join(root_dir(), "last_upgrade"),
    ok = filelib:ensure_dir(Path),
    file:write_file(Path, io_lib:format("~p.~n", [{TargetVsn, Outcome}])).

status_line() ->
    {Current, Permanent} = releases_now(),
    Busy = whereis(gooey_upgrade_in_progress) =/= undefined,
    Last = case file:consult(filename:join(root_dir(), "last_upgrade")) of
        {ok, [{Vsn, Outcome}]} -> io_lib:format("~s:~p", [Vsn, Outcome]);
        _ -> "none"
    end,
    lists:flatten(io_lib:format("STATUS current=~s permanent=~s busy=~p last=~s",
                                [Current, Permanent, Busy, Last])).

%% `release_handler`'s view once it runs; before that (a node that has
%% never been upgraded, or one that restarted), the RELEASES file.
releases_now() ->
    Releases = case whereis(release_handler) of
        undefined ->
            case file:consult(filename:join([root_dir(), "releases", "RELEASES"])) of
                {ok, [Rs]} -> [{V, S} || {release, _, V, _, _, S} <- Rs];
                _ -> []
            end;
        _ -> [{V, S} || {_, V, _, S} <- release_handler:which_releases()]
    end,
    Permanent = case [V || {V, permanent} <- Releases] of [P | _] -> P; [] -> "none" end,
    Current = case [V || {V, current} <- Releases] of [C | _] -> C; [] -> Permanent end,
    {Current, Permanent}.

do_upgrade(Conn, Name, CurrentVsn, NewVsn, PackageBytes) ->
    case releases_now() of
        {_, NewVsn} ->
            %% Already done (a retried request, or a control plane that lost
            %% track of an attempt that did finish).
            emit(Conn, "already_permanent", "vsn=~s", [NewVsn]),
            {ok, NewVsn};
        _ ->
            do_upgrade_now(Conn, Name, CurrentVsn, NewVsn, PackageBytes)
    end.

do_upgrade_now(Conn, Name, CurrentVsn, NewVsn, PackageBytes) ->
    T0 = now_ms(),
    WorkDir = filename:join([root_dir(), "versions", NewVsn]),
    ok = filelib:ensure_dir(filename:join(WorkDir, "x")),
    TarPath = filename:join(WorkDir, "package.tar.gz"),
    ok = file:write_file(TarPath, PackageBytes),
    ok = erl_tar:extract(TarPath, [{cwd, WorkDir}, compressed]),

    Cfg = (gooey_upgrade_gate:read_config(filename:join(WorkDir, "gate.config")))#{app => list_to_atom(Name)},
    Mods = gooey_upgrade_gate:relup_modules(filename:join(WorkDir, "relup"), CurrentVsn),
    emit(Conn, "started", "from=~s to=~s modules=~w", [CurrentVsn, NewVsn, Mods]),

    %% Step 3 of the connection-draining design: refuse to start if the
    %% upgrade would strand or kill a live connection - before a single
    %% thing about the running system has changed.
    T1 = now_ms(),
    case gooey_upgrade_gate:preflight(Cfg, Mods) of
        {abort, AbortReason} ->
            emit(Conn, "preflight_aborted", "~p", [AbortReason]),
            {failed, {preflight_aborted, AbortReason}};
        {ok, Pre} ->
            emit(Conn, "preflight_ok", "connections=~p ms=~p", [maps:get(count, Pre), now_ms() - T1]),
            install_step(Conn, Cfg, Pre, Mods, Name, CurrentVsn, NewVsn, WorkDir, T0)
    end.

install_step(Conn, Cfg, Pre, Mods, Name, CurrentVsn, NewVsn, WorkDir, T0) ->
    ReleasesDir = filename:join(root_dir(), "releases"),
    ok = ensure_release_handler_ready(Name, CurrentVsn, ReleasesDir),

    %% `relup` belongs at the *new* version's own release directory -
    %% see this module's own doc comment, point 3: confirmed by reading
    %% `release_handler`'s own decompiled `do_get_rh_script/4`
    %% (`Relup = filename:join([RelDir, ToVsn, "relup"])`), not guessed.
    NewReleaseDir = filename:join(ReleasesDir, NewVsn),
    ok = filelib:ensure_dir(filename:join(NewReleaseDir, "x")),
    {ok, _} = file:copy(filename:join(WorkDir, "relup"), filename:join(NewReleaseDir, "relup")),

    NewRelFile = filename:join(WorkDir, "start.rel"),
    NewAppDirs = app_dirs_from_package(WorkDir),
    ok = pin_node_versions(NewRelFile, NewAppDirs),
    ok = make_boot(NewRelFile, NewAppDirs),
    %% `install_release/2` also wants a boot script at the fixed name
    %% `start.boot` in the new version's own release directory -
    %% `hot_upgrade.gleam`'s own packaging already names the `.rel`/
    %% `.boot`/`.script` it generates `start.*` for exactly this
    %% reason (see that module's own `package_upgrade/5`).
    {ok, _} = file:copy(filename:join(WorkDir, "start.boot"), filename:join(NewReleaseDir, "start.boot")),

    case release_handler:set_unpacked(NewRelFile, NewAppDirs) of
        {ok, _Vsn} ->
            CcMods = gooey_upgrade_gate:code_change_mods(filename:join(WorkDir, "relup"), CurrentVsn),
            install_and_gate(Conn, Cfg, Pre, Mods, CurrentVsn, NewVsn, T0, CcMods);
        {error, SetUnpackedReason} -> {failed, {set_unpacked_failed, SetUnpackedReason}}
    end.

%% The safety-net sequence: install the new release but do **not** make
%% it permanent - if the node dies in this window a restart brings it
%% back on the old permanent release - watch health for the configured
%% window, and only then `make_permanent/1`; on any failed check, roll
%% back with `install_release(CurrentVsn)` (which loads the old code
%% again via the appup *down* instructions) and move connection state
%% back through each module's `code_change({down, _}, ...)`.
%%
%% Migrating connection processes: `release_handler` only reaches
%% processes under a started OTP application's supervision tree (see
%% `gooey_upgrade_gate`'s own doc comment) - so this suspends, migrates
%% and resumes the app's connection processes itself, around the
%% install, with the same `sys` calls.
install_and_gate(Conn, Cfg, Pre0, Mods, CurrentVsn, NewVsn, T0, CcMods) ->
    ST = maps:get(suspend_timeout_ms, Cfg),
    %% Re-read the connection list right before suspending - a connection
    %% accepted since the pre-flight would otherwise be left out.
    Pids = gooey_upgrade_gate:connection_pids(Cfg),
    Pre = Pre0#{connections := Pids, count := length(Pids)},
    Managed = gooey_upgrade_gate:unmanaged(Pids),
    emit(Conn, "connections", "total=~p migrated_by_agent=~p", [length(Pids), length(Managed)]),
    T1 = now_ms(),
    case gooey_upgrade_gate:suspend(Managed, ST) of
        {error, Stuck} ->
            emit(Conn, "suspend_failed", "stuck=~p", [length(Stuck)]),
            {failed, {suspend_failed, length(Stuck)}};
        {ok, _} ->
            emit(Conn, "suspended", "connections=~p ms=~p", [length(Managed), now_ms() - T1]),
            guarded_install(Conn, Cfg, Pre, Mods, CurrentVsn, NewVsn, T0, CcMods, Managed, T1)
    end.

guarded_install(Conn, Cfg, Pre, Mods, CurrentVsn, NewVsn, T0, CcMods, Managed, TSuspended) ->
    OldVsns = [{M, gooey_upgrade_gate:module_vsn(M)} || {M, _} <- CcMods],
    %% A later DOWNGRADE (after this release was made permanent) needs the
    %% versions the old modules had, once the old code is long unloaded.
    ok = file:write_file(filename:join([root_dir(), "versions", NewVsn, "old_vsns"]),
                         io_lib:format("~p.~n", [{CurrentVsn, OldVsns}])),
    %% Monitors go up *before* the install so a connection process that
    %% dies during the migration itself counts too.
    W = gooey_upgrade_gate:begin_window(Cfg, Pre, Mods),
    try
        T2 = now_ms(),
        case release_handler:install_release(NewVsn, install_opts(Cfg)) of
            {ok, _OtherVsn, _Desc} ->
                emit(Conn, "installed", "ms=~p", [now_ms() - T2]),
                after_install(Conn, Cfg, W, Pre, CurrentVsn, NewVsn, T0, CcMods, Managed, OldVsns, TSuspended);
            {error, Reason} ->
                gooey_upgrade_gate:resume(Managed),
                case node_restarting() of
                    true ->
                        %% Failed *after* the point of no return (e.g. a
                        %% `code_change` crashed mid-script): release_handler
                        %% has already asked init to restart the node, which
                        %% comes back up on the release that is still
                        %% permanent - the old one. OTP's own rollback, with
                        %% the node's in-memory state lost. This process is
                        %% about to be killed with everything else.
                        emit(Conn, "install_failed_node_restarting", "~p", [Reason]),
                        reply_before_restart(Conn, NewVsn,
                            {rolled_back, [{install_failed_node_restarting_on, CurrentVsn}]});
                    false ->
                        %% Failed cleanly before the point of no return (e.g.
                        %% `{old_processes, Mod}` from a soft purge) - nothing changed.
                        emit(Conn, "install_refused", "~p", [Reason]),
                        {failed, {install_release_failed, Reason}}
                end
        end
    catch Class:Err:Stack ->
        gooey_upgrade_gate:resume(Managed),
        erlang:raise(Class, Err, Stack)
    after
        gooey_upgrade_gate:end_window(W)
    end.

after_install(Conn, Cfg, W, Pre, CurrentVsn, NewVsn, T0, CcMods, Managed, OldVsns, TSuspended) ->
    case gooey_upgrade_gate:migrate(Managed, CcMods, OldVsns, maps:get(code_change_timeout_ms, Cfg)) of
        {ok, Migrated} ->
            gooey_upgrade_gate:resume(Managed),
            emit(Conn, "migrated", "connections=~p suspended_ms=~p", [length(Migrated), now_ms() - TSuspended]),
            gate_window(Conn, Cfg, W, Pre, CurrentVsn, NewVsn, T0, CcMods, Managed, Migrated, OldVsns);
        {failed, Failures, Migrated} ->
            %% A state conversion crashed. Those processes are still
            %% suspended holding old-shaped state under new code: roll
            %% back before anything resumes them.
            emit(Conn, "code_change_failed", "failed=~p sample=~p",
                 [length(Failures), lists:sublist([R || {_, R} <- Failures], 3)]),
            rollback(Conn, Cfg, Pre, CurrentVsn, NewVsn, [{code_change_failed, length(Failures)}],
                     T0, CcMods, Managed, Migrated, OldVsns, true)
    end.

%% Rolls a node that already made `CurrentVsn` permanent back to
%% `TargetVsn` - the path a failed soak takes (same suspend, down-migrate,
%% install, verify), started on request, then made permanent.
do_downgrade(Conn, _Name, CurrentVsn, TargetVsn) ->
    T0 = now_ms(),
    case releases_now() of
        {TargetVsn, TargetVsn} ->
            emit(Conn, "already_permanent", "vsn=~s", [TargetVsn]),
            {ok, TargetVsn};
        {CurrentVsn, _} ->
            WorkDir = filename:join([root_dir(), "versions", CurrentVsn]),
            {ok, [{TargetVsn, OldVsns}]} = file:consult(filename:join(WorkDir, "old_vsns")),
            Cfg = (gooey_upgrade_gate:read_config(filename:join(WorkDir, "gate.config")))#{app => undefined},
            CcMods = gooey_upgrade_gate:code_change_mods(filename:join(WorkDir, "relup"), TargetVsn),
            Pids = gooey_upgrade_gate:connection_pids(Cfg),
            Managed = gooey_upgrade_gate:unmanaged(Pids),
            Pre = #{connections => Pids, count => length(Pids)},
            emit(Conn, "downgrade_started", "from=~s to=~s", [CurrentVsn, TargetVsn]),
            case rollback(Conn, Cfg, Pre, TargetVsn, CurrentVsn, [downgrade_requested], T0,
                          CcMods, Managed, Managed, OldVsns, false) of
                {rolled_back, _} -> make_permanent(Conn, TargetVsn, T0);
                Other -> Other
            end;
        {Actual, _} ->
            {failed, {not_current, CurrentVsn, Actual}}
    end.

%% `release_handler` answers an install that failed after the point of no
%% return with `{error, Reason}` too - and *then* calls `init:restart()`
%% (see its `handle_call({install_release, ...})`). A second call to it is
%% only served once that has happened, and init handles requests in
%% order, so asking init afterwards tells the two apart.
node_restarting() ->
    _ = (try release_handler:which_releases() catch _:_ -> [] end),
    case init:get_status() of
        {stopping, _} -> true;
        _ -> false
    end.

%% init is already taking the node down: the final line goes out *now*,
%% not on the way back up the call stack, and before anything that needs
%% kernel services init may already have stopped - on a 1-vCPU VM, writing
%% the outcome file first failed (the file server was going down with the
%% node) and the verdict never left. The socket still works. The reason is
%% kept short; the full one is in the event just sent. Recording the
%% outcome is best effort: STATUS after the restart reports an unfinished
%% attempt as `in_progress`, which the control plane reads the same way.
reply_before_restart(Conn, TargetVsn, Result) ->
    send_reply(Conn, Result),
    catch_all(fun() -> record_outcome(TargetVsn, outcome_of(Result)) end),
    {already_replied, Result}.

catch_all(Fun) ->
    try Fun() catch _:_ -> ok end.

install_opts(Cfg) ->
    [{update_paths, true},
     {suspend_timeout, maps:get(suspend_timeout_ms, Cfg)},
     {code_change_timeout, maps:get(code_change_timeout_ms, Cfg)}].

gate_window(Conn, Cfg, W, Pre, CurrentVsn, NewVsn, T0, CcMods, Managed, Migrated, OldVsns) ->
    emit(Conn, "soaking", "window_ms=~p", [maps:get(window_ms, Cfg)]),
    T3 = now_ms(),
    case gooey_upgrade_gate:run_window(W, maps:get(window_ms, Cfg)) of
        {healthy, Report} ->
            emit(Conn, "health_passed", "ms=~p ~p", [now_ms() - T3, Report]),
            make_permanent(Conn, NewVsn, T0);
        {unhealthy, Reasons, Report} ->
            emit(Conn, "health_failed", "~p report=~p", [Reasons, Report]),
            rollback(Conn, Cfg, Pre, CurrentVsn, NewVsn, Reasons, T0, CcMods, Managed, Migrated, OldVsns, false)
    end.

make_permanent(Conn, NewVsn, T0) ->
    case release_handler:make_permanent(NewVsn) of
        ok ->
            emit(Conn, "permanent", "total_ms=~p", [now_ms() - T0]),
            {ok, NewVsn};
        {error, {service_update_failed, _} = Warning} ->
            %% Only reachable on native Windows (`release_handler`'s
            %% `do_make_permanent` runs this branch only for
            %% `{win32, nt}` - see docs/hot-upgrade-deploy.md); the health
            %% gate has already passed and the new code is live.
            emit(Conn, "permanent_windows_service_warning", "~p", [Warning]),
            {ok, NewVsn};
        {error, PermReason} ->
            {failed, {make_permanent_failed, PermReason}}
    end.

%% Roll back, in OTP's own downgrade order: with the *newer* code still
%% loaded, migrate the processes the agent migrated on the way up back
%% down - `code_change({down, OldVsn}, ...)` runs in the newer code,
%% which knows both state shapes - and only then `install_release(CurrentVsn)`,
%% which loads the old code back (and does the same for supervised
%% processes through the appup's own down instructions). If the rollback
%% itself fails or leaves the node unhealthy, report `needs_restart` and
%% stop the node (see `stop_node_if_needed/1`): it comes back on the old
%% release, which is still the permanent one. If even that restart fails,
%% the control plane falls back to a cold redeploy of the old release and
%% marks the deploy `rollback_failed`.
rollback(Conn, Cfg, Pre, CurrentVsn, NewVsn, Reasons, T0, CcMods, Managed, Migrated, OldVsns, AlreadySuspended) ->
    emit(Conn, "rollback_started", "releases=~p", [release_handler:which_releases()]),
    T4 = now_ms(),
    Alive = [P || P <- Managed, is_process_alive(P)],
    case AlreadySuspended of
        true -> ok;
        false ->
            Got = gooey_upgrade_gate:suspend_best_effort(Alive, maps:get(suspend_timeout_ms, Cfg)),
            emit(Conn, "rollback_suspended", "connections=~p of ~p", [length(Got), length(Alive)])
    end,
    ToDown = [P || P <- Migrated, is_process_alive(P)],
    DownVsns = [{M, {down, V}} || {M, V} <- OldVsns],
    case gooey_upgrade_gate:migrate(ToDown, CcMods, DownVsns, maps:get(code_change_timeout_ms, Cfg)) of
        {failed, Failures, _} ->
            gooey_upgrade_gate:resume(Alive),
            emit(Conn, "rollback_code_change_failed", "~p", [lists:sublist(Failures, 3)]),
            {failed, {needs_restart, {rollback_code_change_failed, length(Failures), Reasons}}};
        {ok, _} ->
            Result = release_handler:install_release(CurrentVsn, install_opts(Cfg)),
            gooey_upgrade_gate:resume(Alive),
            case Result of
                {ok, _, _} ->
                    emit(Conn, "rollback_installed", "ms=~p migrated_back=~p", [now_ms() - T4, length(ToDown)]),
                    verify_rollback(Conn, Cfg, Pre, Reasons, T0);
                {error, RbReason} ->
                    case node_restarting() of
                        true ->
                            %% The downgrade script itself failed after its
                            %% point of no return: OTP restarts the node on the
                            %% permanent (old) release anyway.
                            emit(Conn, "rollback_failed_node_restarting", "~p", [RbReason]),
                            reply_before_restart(Conn, NewVsn,
                                {rolled_back, [{rollback_restarted_node_on, CurrentVsn} | Reasons]});
                        false ->
                            emit(Conn, "rollback_failed", "~p new=~s", [RbReason, NewVsn]),
                            {failed, {needs_restart, {rollback_failed, RbReason, Reasons}}}
                    end
            end
    end.

%% After a rollback: a short second health window over whichever
%% connections survived, so a rollback that "succeeded" into a still-
%% broken node is reported as such rather than as a clean rollback.
verify_rollback(Conn, Cfg, Pre, Reasons, T0) ->
    Alive = [P || P <- maps:get(connections, Pre), is_process_alive(P)],
    %% The old code is known-good: no warm-up allowance.
    W = gooey_upgrade_gate:begin_window(Cfg#{grace_ms := 0}, #{connections => Alive, count => length(Alive)}, []),
    try
        Window = maps:get(rollback_check_ms, Cfg, 1000),
        case gooey_upgrade_gate:run_window(W, Window) of
            {healthy, Report} ->
                emit(Conn, "rolled_back", "survivors=~p total_ms=~p ~p", [length(Alive), now_ms() - T0, Report]),
                {rolled_back, Reasons};
            {unhealthy, RbReasons, _} ->
                emit(Conn, "rollback_unhealthy", "~p", [RbReasons]),
                {failed, {needs_restart, {rollback_unhealthy, RbReasons, Reasons}}}
        end
    after
        gooey_upgrade_gate:end_window(W)
    end.

now_ms() -> erlang:monotonic_time(millisecond).

%% One `EVENT <phase> <detail>` line per step, sent as it happens (the
%% caller - node-agent - reads until the final `OK`/`ROLLEDBACK`/`FAILED`
%% line and forwards them all to the control plane, which stores each as
%% a deploy event). Timings ride along in the detail text.
emit(Conn, Phase, Fmt, Args) ->
    Detail = lists:flatten(io_lib:format(Fmt, Args)),
    Flat = re:replace(Detail, "[\r\n]+", " ", [global, {return, list}]),
    gen_tcp:send(Conn, ["EVENT ", Phase, " ", Flat, "\n"]).

%% Bootstraps `release_handler`'s own bookkeeping for the release this
%% node is *already* running, using the live node's actual application
%% list/versions/code paths as the source of truth - this node was
%% never booted via `-boot`, so there is nothing for `release_handler`
%% to already know about otherwise.
%%
%% **Ordering confirmed only by running this against a real node, not
%% assumed** - see this module's own doc comment, point 1:
%% `release_handler`'s gen_server determines "what's the current
%% permanent release" by reading the `RELEASES` file *once*, at its own
%% startup, not on every call - starting `sasl` first and calling
%% `create_RELEASES/4` afterward leaves it thinking the release is
%% whatever bare `erlang:system_info(otp_release)` bootstrap value it
%% saw with no `RELEASES` file yet (this OTP install's own version,
%% "29" - a real, confusing failure mode, not a hypothetical one), and
%% writing a `RELEASES` file to disk afterward doesn't make an
%% already-running gen_server re-read it. The file must exist *before*
%% `sasl` (and therefore `release_handler`) ever starts - so this
%% writes it (via `create_RELEASES`, which itself needs no running
%% `sasl`) first, and only starts `sasl` once that's done. A no-op on
%% every call after the first (`sasl_started/0`) - once `release_handler`
%% is up, it correctly tracks its own current/permanent version on its
%% own for every later hot upgrade; calling `create_RELEASES` again
%% would be wrong, not just redundant.
ensure_release_handler_ready(Name, CurrentVsn, ReleasesDir) ->
    case sasl_started() of
        true ->
            ok;
        false ->
            ok = filelib:ensure_dir(filename:join(ReleasesDir, "x")),
            RelFile = write_current_rel_file(Name, CurrentVsn),
            AppDirs = current_app_dirs(),
            case release_handler:create_RELEASES(root_dir(), ReleasesDir, RelFile, AppDirs) of
                ok -> ok;
                {error, Reason} -> throw({create_releases_failed, Reason})
            end,
            %% Rolling back *to* this release needs its `start.boot` too:
            %% a downgrade loads the target release's app specs from it
            %% (found by the automatic-rollback harness, whose fixture is
            %% a real OTP application - the rollback failed with
            %% `{no_such_file, ".../releases/<old>/start.boot"}`).
            ok = make_boot(RelFile, AppDirs),
            ok = filelib:ensure_dir(filename:join([ReleasesDir, CurrentVsn, "x"])),
            {ok, _} = file:copy(filename:rootname(RelFile) ++ ".boot",
                                filename:join([ReleasesDir, CurrentVsn, "start.boot"])),
            ok = application:load(sasl),
            ok = application:set_env(sasl, releases_dir, ReleasesDir),
            {ok, _} = application:ensure_all_started(sasl),
            ok
    end.

sasl_started() ->
    lists:keymember(sasl, 1, application:which_applications()).

write_current_rel_file(Name, Vsn) ->
    Apps = [{App, app_vsn(App)} || {App, _Desc, _Vsn} <- application:which_applications()],
    ErtsVsn = erlang:system_info(version),
    Term = {release, {Name, Vsn}, {erts, ErtsVsn}, Apps},
    Path = filename:join([root_dir(), "tmp", Vsn, "current.rel"]),
    ok = filelib:ensure_dir(Path),
    ok = file:write_file(Path, io_lib:format("~p.~n", [Term])),
    Path.

current_app_dirs() ->
    LinkRoot = filename:join(root_dir(), "current-lib"),
    ok = filelib:ensure_dir(filename:join(LinkRoot, "x")),
    [current_app_dir(LinkRoot, App) || {App, _Desc, _Vsn} <- application:which_applications()].

%% See this module's own doc comment, point 2: `create_RELEASES/4`
%% wants `Dir` to already be the *parent* of a real `App-Vsn/ebin`
%% directory. A real OTP app (`kernel`/`stdlib`/`sasl`) already lives
%% at exactly that shape, so its own parent is correct as-is; gleam's
%% flat shipment layout (`<app>/ebin`, no version suffix) doesn't, so
%% this copies that app's real `ebin` into a conventionally-named
%% directory once (guarded so a second hot-upgrade attempt against the
%% same current version doesn't redo the copy).
current_app_dir(LinkRoot, App) ->
    Vsn = app_vsn(App),
    RealDir = app_real_dir(App),
    ExpectedName = atom_to_list(App) ++ "-" ++ Vsn,
    case filename:basename(RealDir) of
        ExpectedName ->
            {App, Vsn, filename:dirname(RealDir)};
        _ ->
            LinkPath = filename:join(LinkRoot, ExpectedName),
            case filelib:is_dir(LinkPath) of
                true -> ok;
                false -> ok = copy_tree(RealDir, LinkPath)
            end,
            {App, Vsn, LinkRoot}
    end.

copy_tree(Src, Dest) ->
    ok = filelib:ensure_dir(filename:join(Dest, "x")),
    {ok, Entries} = file:list_dir(Src),
    lists:foreach(fun(Entry) ->
        SrcPath = filename:join(Src, Entry),
        DestPath = filename:join(Dest, Entry),
        case filelib:is_dir(SrcPath) of
            true -> copy_tree(SrcPath, DestPath);
            false ->
                ok = filelib:ensure_dir(DestPath),
                {ok, _} = file:copy(SrcPath, DestPath)
        end
    end, Entries),
    ok.

app_vsn(App) ->
    case application:get_key(App, vsn) of
        {ok, Vsn} -> Vsn;
        undefined -> "0.0.0"
    end.

%% `code:lib_dir/1` resolves this correctly even for gleam's own
%% `<app>/ebin` shipment layout (no `-Vsn` suffix) - it searches the
%% actual code path for App's own entry rather than assuming the
%% conventional `App-Vsn` directory name. The `where_is_file` fallback
%% only matters for an app that was never added via a plain directory
%% (shouldn't happen for anything `which_applications/0` lists here,
%% kept defensive rather than assumed).
app_real_dir(App) ->
    case code:lib_dir(App) of
        {error, bad_name} ->
            case code:where_is_file(atom_to_list(App) ++ ".app") of
                non_existing -> throw({no_lib_dir, App});
                Path -> filename:dirname(filename:dirname(Path))
            end;
        Dir -> Dir
    end.

%% The package's `.rel` is generated on the control-plane host, so the
%% apps it doesn't ship (erts, kernel, stdlib, sasl) carry *that* host's
%% OTP versions - found on the first run against the VM image's own
%% runtime, where RELEASES then listed kernel/sasl versions that don't
%% exist on the node. Pins them to what this node actually runs, so
%% RELEASES describes the node rather than the build host.
pin_node_versions(RelFile, PackageApps) ->
    {ok, [{release, NameVsn, {erts, _}, Apps}]} = file:consult(RelFile),
    Shipped = [App || {App, _Vsn, _Dir} <- PackageApps],
    Pinned = [pin_app(App, Shipped) || App <- Apps],
    Term = {release, NameVsn, {erts, erlang:system_info(version)}, Pinned},
    file:write_file(RelFile, io_lib:format("~p.~n", [Term])).

%% `install_release/2` loads every app spec in the new release's
%% `start.boot` into the application controller - so the host-built boot
%% would also replace kernel/stdlib/sasl's *specs* (vsn, env defaults)
%% with the build host's: after one upgrade, `application:get_key(kernel,
%% vsn)` on the VM reported the host's kernel version. Regenerated here
%% from the pinned `.rel` with `systools` (part of sasl, so present on
%% every node that can hot-upgrade at all).
make_boot(RelFile, PackageApps) ->
    Paths = [filename:join([Dir, atom_to_list(App) ++ "-" ++ Vsn, "ebin"]) || {App, Vsn, Dir} <- PackageApps],
    case systools:make_script(filename:rootname(RelFile), [{path, Paths}, {outdir, filename:dirname(RelFile)}, silent]) of
        {ok, _Module, _Warnings} -> ok;
        ok -> ok;
        {error, Module, Error} -> throw({make_boot_failed, Module:format_error(Error)});
        error -> throw(make_boot_failed)
    end.

pin_app(App, Shipped) ->
    Name = element(1, App),
    case lists:member(Name, Shipped) of
        true -> App;
        false ->
            case application:get_key(Name, vsn) of
                {ok, Vsn} -> setelement(2, App, Vsn);
                undefined -> App
            end
    end.

%% The package this module receives lays every app out at
%% `apps/<app>-<vsn>/ebin/*` (see `hot_upgrade.gleam`'s own
%% `package_upgrade/2`/`stage_app`) - the exact convention
%% `set_unpacked/2` wants directly (see this module's own doc comment,
%% point 2), one shared parent (`apps/`) for every app, no per-app
%% workaround needed the way `current_app_dir/2` needs one.
app_dirs_from_package(WorkDir) ->
    AppsDir = filename:join(WorkDir, "apps"),
    {ok, Entries} = file:list_dir(AppsDir),
    lists:filtermap(fun(AppVsnDir) ->
        EbinDir = filename:join([AppsDir, AppVsnDir, "ebin"]),
        case filelib:wildcard(filename:join(EbinDir, "*.app")) of
            [AppFile] ->
                case file:consult(AppFile) of
                    {ok, [{application, AppAtom, Props}]} ->
                        Vsn = proplists:get_value(vsn, Props, "0.0.0"),
                        {true, {AppAtom, Vsn, AppsDir}};
                    _ ->
                        false
                end;
            _ ->
                false
        end
    end, Entries).

root_dir() ->
    case os:getenv("GOOEY_RELEASE_ROOT") of
        false -> "/release";
        Dir -> Dir
    end.

send_reply(_Conn, {already_replied, _}) ->
    ok;
send_reply(Conn, {status, Line}) ->
    gen_tcp:send(Conn, [Line, "\n"]);
send_reply(Conn, {ok, Vsn}) ->
    gen_tcp:send(Conn, ["OK ", Vsn, "\n"]);
send_reply(Conn, {rolled_back, Reasons}) ->
    Formatted = lists:flatten(io_lib:format("~p", [Reasons])),
    Safe = re:replace(Formatted, "[\r\n]+", " ", [global, {return, list}]),
    gen_tcp:send(Conn, ["ROLLEDBACK ", Safe, "\n"]);
send_reply(Conn, {failed, Reason}) ->
    Formatted = lists:flatten(io_lib:format("~p", [Reason])),
    Safe = re:replace(Formatted, "[\r\n]+", " ", [global, {return, list}]),
    gen_tcp:send(Conn, ["FAILED ", Safe, "\n"]).
