%% Connection-draining safeguards for a hot upgrade, run inside the same
%% BEAM node as the tenant release (staged next to
%% `gooey_upgrade_agent.erl`, which drives it - see that module for the
%% wire protocol and the `release_handler` sequence around these calls).
%%
%% Three jobs, in the order the agent uses them:
%%
%%   1. `preflight/2` - before *anything* about the release changes,
%%      refuse to proceed if the upgrade would strand or kill a live
%%      connection: a module the upgrade replaces still has *old-old*
%%      code with processes running it (a hard purge would kill them -
%%      the classic cause of dropped connections, and the reason the
%%      generated appups use `soft_purge`), or a connection process
%%      doesn't answer a system message within a timeout
%%      (`release_handler` *silently skips* a process that won't suspend -
%%      it isn't aborted, it just never gets its `code_change/3` call,
%%      and then crashes on its first message after the new code, with
%%      old-shaped state, loads; confirmed by reading
%%      `release_handler_1:suspend/3`).
%%   2. `begin_window/3` + `run_window/3` - the soak window: after
%%      `release_handler:install_release/2` but *before*
%%      `make_permanent/1`, watch the node for the configured window and
%%      decide healthy/unhealthy. Signals: the release app still running
%%      (if it was when the window opened), a crash loop (supervisor
%%      child restarts over a rate, or any supervisor giving up - see
%%      "Crash-loop detection" below), consecutive failed or timed-out
%%      runs of the app-defined health function, abnormal exits among the
%%      connection processes that existed before the upgrade, connections
%%      lost, optionally error-level log events, and - just before
%%      permanence - processes still running old code (`make_permanent`
%%      hard-purges leftover old code, which would kill them). Restarts
%%      and failed probes during the first `grace_ms` don't count.
%%   3. `end_window/1` - tear the monitors/log handler down.
%%
%% Everything here is read-only against the running system: it never
%% suspends, purges, or restarts anything itself (`preflight/2` purges
%% only old code that has *no* process using it).
-module(gooey_upgrade_gate).
-export([
    default_config/0, read_config/1, relup_modules/2,
    preflight/2, begin_window/3, run_window/2, end_window/1,
    health_once/2, log/2,
    connection_pids/1, suspend_best_effort/2, unmanaged/1, suspend/2, resume/1,
    code_change_mods/2, module_vsn/1, migrate/4, callback_module/1, frozen/2
]).

%% Config keys (all optional - see `default_config/0`):
%%   window_ms, poll_ms              - the health-gate window and its poll interval
%%   suspend_timeout_ms              - release_handler's per-process suspend timeout
%%   code_change_timeout_ms          - release_handler's per-process code_change timeout
%%   probe_timeout_ms                - preflight responsiveness probe timeout
%%   max_abnormal_exits              - abnormal exits among pre-upgrade connection pids
%%   max_lost_ratio                  - fraction of pre-upgrade connections allowed to be gone
%%   max_error_reports               - error-level log events allowed during the window
%%                                     (`infinity` disables the signal)
%%   connections                     - {Module, Function}: () -> [pid()] | [{Type, [pid()]}]
%%   health                          - {Module, Function}: () -> ok | {error, Reason}
%%   grace_ms                        - start of the window in which restarts and
%%                                     failed health probes don't count (warm-up)
%%   health_failures                 - consecutive failed probes that fail the window
%%   health_timeout_ms               - a probe that hasn't returned by then has failed
%%   max_restarts, restart_window_ms - supervisor child restarts within the sliding
%%                                     window that count as a crash loop
%%   app                             - the release app (set by the agent): if it was
%%                                     running when the window opened, it must stay up
default_config() ->
    #{
        window_ms => 30000,
        poll_ms => 500,
        suspend_timeout_ms => 5000,
        code_change_timeout_ms => 5000,
        probe_timeout_ms => 1000,
        max_abnormal_exits => 0,
        max_lost_ratio => 0.05,
        max_error_reports => infinity,
        connections => undefined,
        health => undefined,
        grace_ms => 2000,
        health_failures => 3,
        health_timeout_ms => 2000,
        max_restarts => 5,
        restart_window_ms => 10000,
        app => undefined
    }.

%% `gate.config` is an Erlang term file holding one proplist (written by
%% `hot_upgrade.gleam`) - absent or unreadable falls back to defaults
%% entirely, never fails the upgrade over a config problem.
read_config(Path) ->
    Defaults = default_config(),
    case file:consult(Path) of
        {ok, [Props]} when is_list(Props) -> maps:merge(Defaults, maps:from_list(Props));
        _ -> Defaults
    end.

%% The modules an upgrade from `CurVsn` actually touches, read from the
%% relup's own instruction list for that version.
relup_modules(RelupFile, CurVsn) ->
    case file:consult(RelupFile) of
        {ok, [{_NewVsn, UpFrom, _Down}]} ->
            case lists:keyfind(CurVsn, 1, UpFrom) of
                {CurVsn, _Descr, Instrs} -> lists:usort(lists:flatmap(fun instr_modules/1, Instrs));
                false -> []
            end;
        _ -> []
    end.

instr_modules({load, {Mod, _, _}}) -> [Mod];
instr_modules({remove, {Mod, _, _}}) -> [Mod];
instr_modules({suspend, Mods}) -> [module_of(M) || M <- Mods];
instr_modules({code_change, _Dir, Mods}) -> [Mod || {Mod, _} <- Mods];
instr_modules({code_change, Mods}) -> [Mod || {Mod, _} <- Mods];
instr_modules(_) -> [].

module_of({Mod, _Timeout}) -> Mod;
module_of(Mod) -> Mod.

%% -> {ok, #{connections => [pid()], count => integer()}} | {abort, Reason}
preflight(Cfg, Mods) ->
    case old_code_stragglers(Mods) of
        [] ->
            Pids = connection_pids(Cfg),
            case unresponsive(Pids, maps:get(probe_timeout_ms, Cfg)) of
                [] -> {ok, #{connections => Pids, count => length(Pids)}};
                Stuck -> {abort, {unresponsive_connections, length(Stuck), sample(Stuck)}}
            end;
        Stragglers ->
            {abort, {old_code_in_use, Stragglers}}
    end.

%% Modules whose *old* code still has processes on it. A module with old
%% code and no such processes is purged here (`code:soft_purge/1` - never
%% kills anything) so the upcoming load has a free slot.
old_code_stragglers(Mods) ->
    lists:flatmap(fun(Mod) ->
        case erlang:check_old_code(Mod) of
            false -> [];
            true ->
                Users = [P || P <- erlang:processes(), erlang:check_process_code(P, Mod) =:= true],
                case Users of
                    [] -> code:soft_purge(Mod), [];
                    _ -> [{Mod, length(Users)}]
                end
        end
    end, Mods).

connection_pids(Cfg) ->
    case maps:get(connections, Cfg) of
        undefined -> [];
        {M, F} -> flatten_pids(apply(M, F, []))
    end.

flatten_pids(List) ->
    lists:flatmap(fun
        ({_Type, Pids}) when is_list(Pids) -> Pids;
        (Pid) when is_pid(Pid) -> [Pid]
    end, List).

%% Parallel `sys:get_status/2` probes - the same system-message path
%% `release_handler` suspends through, so a process that can't answer
%% this in time can't be suspended either.
unresponsive([], _Timeout) -> [];
unresponsive(Pids, Timeout) ->
    Self = self(),
    Ref = make_ref(),
    lists:foreach(fun(P) ->
        spawn(fun() ->
            R = try sys:get_status(P, Timeout) of _ -> ok catch _:_ -> stuck end,
            Self ! {Ref, P, R}
        end)
    end, Pids),
    collect_probes(Ref, length(Pids), Timeout + 2000, []).

collect_probes(_Ref, 0, _Timeout, Stuck) -> Stuck;
collect_probes(Ref, N, Timeout, Stuck) ->
    receive
        {Ref, P, stuck} -> collect_probes(Ref, N - 1, Timeout, [P | Stuck]);
        {Ref, _P, ok} -> collect_probes(Ref, N - 1, Timeout, Stuck)
    after Timeout -> Stuck
    end.

sample(L) -> lists:sublist(L, 5).

%% Starts watching: monitors every pre-upgrade connection process and
%% installs a logger handler counting error-level events and recording
%% supervisor restarts. Must be called by the process that will call
%% `run_window/2` (monitor messages go to the caller).
begin_window(Cfg, Pre, Mods) ->
    Pids = maps:get(connections, Pre),
    Monitors = maps:from_list([{erlang:monitor(process, P), P} || P <- Pids]),
    Counter = atomics:new(1, []),
    Restarts = ets:new(gooey_gate_restarts, [duplicate_bag, public]),
    HandlerId = list_to_atom("gooey_gate_" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = logger:add_handler(HandlerId, ?MODULE, #{config => #{counter => Counter, restarts => Restarts}}),
    App = maps:get(app, Cfg),
    #{
        cfg => Cfg, pre_pids => Pids, pre_count => length(Pids), mods => Mods,
        monitors => Monitors, downs => [], handler => HandlerId, counter => Counter,
        restarts => Restarts, health_fails => 0,
        app_was_running => App =/= undefined andalso app_running(App),
        started => erlang:monotonic_time(millisecond)
    }.

end_window(#{handler := Id, monitors := Monitors, restarts := Restarts}) ->
    logger:remove_handler(Id),
    ets:delete(Restarts),
    lists:foreach(fun(Ref) -> erlang:demonitor(Ref, [flush]) end, maps:keys(Monitors)),
    ok.

%% ---------------------------------------------------------------------
%% Crash-loop detection. A minimal supervisor-restart capture: this
%% logger handler records every supervisor `child_terminated` report (a
%% child died and is being restarted) and every supervisor that gave up
%% (`reached_max_restart_intensity`), timestamped, for the window to
%% rate. Deliberately self-contained so the separate "supervisor restart
%% event capture" work can replace it with a shared source of the same
%% events.
%% ---------------------------------------------------------------------

%% Logger handler callback - runs in the logging process, so it only
%% counts and records; the window process does the judging.
log(#{level := Level, msg := Msg}, #{config := #{counter := Counter, restarts := Restarts}})
  when Level =:= error; Level =:= critical; Level =:= alert; Level =:= emergency ->
    atomics:add(Counter, 1, 1),
    Now = erlang:monotonic_time(millisecond),
    case supervisor_event(Msg) of
        none -> ok;
        Event -> catch ets:insert(Restarts, {Event, Now})
    end,
    ok;
log(_Event, _Config) ->
    ok.

supervisor_event({report, #{label := {supervisor, child_terminated}}}) -> restart;
supervisor_event({report, #{label := {supervisor, shutdown}, report := Report}}) ->
    case proplists:get_value(reason, Report) of
        reached_max_restart_intensity -> {gave_up, proplists:get_value(supervisor, Report)};
        _ -> none
    end;
supervisor_event(_) -> none.

%% -> {healthy, Report} | {unhealthy, Reasons, Report}. Polls until the
%% window elapses (returning early on the first failing poll), then does
%% the final old-code-stragglers check.
run_window(W0, Window) ->
    %% The window is measured from *now* (after the install returned),
    %% not from `begin_window/3` - monitors are set up before the install
    %% so exits during the code migration itself are still counted, but
    %% the install's own duration isn't part of the health window.
    Started = erlang:monotonic_time(millisecond),
    #{cfg := Cfg} = W0,
    loop(W0#{started := Started}, Started + Window, maps:get(poll_ms, Cfg)).

loop(W, Deadline, Poll) ->
    W1 = drain_downs(W),
    case evaluate(W1) of
        {[], W2} ->
            case erlang:monotonic_time(millisecond) >= Deadline of
                true -> finish(W2);
                false -> timer:sleep(Poll), loop(W2, Deadline, Poll)
            end;
        {Reasons, W2} ->
            {unhealthy, Reasons, report(W2)}
    end.

finish(W = #{cfg := Cfg, pre_pids := Pids}) ->
    %% Two last checks before permanence: leftover old code that
    %% `make_permanent` would hard-purge (killing whatever still runs it),
    %% and connection processes that are alive but frozen - still
    %% suspended, or not answering system messages (e.g. a failed
    %% `code_change` left them suspended).
    Frozen = frozen(Pids, maps:get(probe_timeout_ms, Cfg)),
    Reasons = lists:flatten([
        case stragglers(W) of [] -> []; S -> [{old_code_would_be_purged, S}] end,
        case Frozen of [] -> []; _ -> [{connections_frozen, length(Frozen)}] end
    ]),
    case Reasons of
        [] -> {healthy, report(W)};
        _ -> {unhealthy, Reasons, report(W)}
    end.

stragglers(#{mods := Mods}) -> old_code_stragglers_readonly(Mods).

%% Like `old_code_stragglers/1` but never purges - by the time this runs
%% the new release is installed, and leftover old code is exactly what
%% `make_permanent/1` would hard-purge.
old_code_stragglers_readonly(Mods) ->
    lists:flatmap(fun(Mod) ->
        case erlang:check_old_code(Mod) of
            false -> [];
            true ->
                Users = [P || P <- erlang:processes(), erlang:check_process_code(P, Mod) =:= true],
                case Users of [] -> []; _ -> [{Mod, length(Users)}] end
        end
    end, Mods).

drain_downs(W = #{monitors := Monitors, downs := Downs}) ->
    receive
        {'DOWN', Ref, process, Pid, Reason} when is_map_key(Ref, Monitors) ->
            drain_downs(W#{downs := [{Pid, Reason} | Downs], monitors := maps:remove(Ref, Monitors)})
    after 0 -> W
    end.

%% One poll of the window: every signal against the current state, with
%% the consecutive-health-failure count carried forward. -> {[Reason], W}
evaluate(W = #{cfg := Cfg, health_fails := Fails, started := Started}) ->
    InGrace = erlang:monotonic_time(millisecond) < Started + maps:get(grace_ms, Cfg),
    {HealthReasons, Fails1} =
        case health_fun(Cfg) of
            [] -> {[], 0};
            _ when InGrace -> {[], 0};
            Failure ->
                N = Fails + 1,
                case N >= maps:get(health_failures, Cfg) of
                    true -> {[{health_failed_consecutively, N, Failure}], N};
                    false -> {[], N}
                end
        end,
    W1 = W#{health_fails := Fails1},
    {lists:flatten([health_once(W1, false), app_stopped(W1), crash_loop(W1), HealthReasons]), W1}.

app_stopped(#{app_was_running := false}) -> [];
app_stopped(#{cfg := #{app := App}}) ->
    case app_running(App) of
        true -> [];
        false -> [{app_stopped, App}]
    end.

app_running(App) -> lists:keymember(App, 1, application:which_applications()).

%% A supervisor giving up is a crash loop outright; otherwise it takes
%% `max_restarts` child restarts within the sliding `restart_window_ms`,
%% not counting the grace period.
crash_loop(#{cfg := Cfg, restarts := Restarts, started := Started}) ->
    Now = erlang:monotonic_time(millisecond),
    case [Sup || {{gave_up, Sup}, _} <- ets:tab2list(Restarts)] of
        [Sup | _] -> [{crash_loop, {supervisor_gave_up, Sup}}];
        [] ->
            Since = max(Started + maps:get(grace_ms, Cfg), Now - maps:get(restart_window_ms, Cfg)),
            Recent = length([T || {restart, T} <- ets:lookup(Restarts, restart), T >= Since]),
            case Recent >= maps:get(max_restarts, Cfg) of
                true -> [{crash_loop, {restarts, Recent, maps:get(restart_window_ms, Cfg)}}];
                false -> []
            end
    end.

%% The connection and log-volume signals against the current window
%% state (the health function is `evaluate/1`'s). -> [Reason]
health_once(W, _Final) ->
    #{cfg := Cfg, pre_count := PreCount, downs := Downs, counter := Counter, pre_pids := PrePids} = W,
    Abnormal = [D || {_P, R} = D <- Downs, abnormal(R)],
    Alive = length([P || P <- PrePids, is_process_alive(P)]),
    Lost = PreCount - Alive,
    Errors = atomics:get(Counter, 1),
    lists:flatten([
        case length(Abnormal) > maps:get(max_abnormal_exits, Cfg) of
            true -> [{abnormal_exits, length(Abnormal), sample_reasons(Abnormal)}];
            false -> []
        end,
        case PreCount > 0 andalso (Lost / PreCount) > maps:get(max_lost_ratio, Cfg) of
            true -> [{connections_lost, Lost, PreCount}];
            false -> []
        end,
        case Errors > maps:get(max_error_reports, Cfg) of
            true -> [{error_reports, Errors}];
            false -> []
        end
    ]).

abnormal(normal) -> false;
abnormal(shutdown) -> false;
abnormal({shutdown, _}) -> false;
abnormal(_) -> true.

sample_reasons(Abnormal) ->
    lists:usort([R || {_, R} <- lists:sublist(Abnormal, 5)]).

%% Runs the app's health function in its own process: a hung app must
%% fail the probe (after `health_timeout_ms`), never hang the gate.
health_fun(Cfg) ->
    case maps:get(health, Cfg) of
        undefined -> [];
        {M, F} ->
            Self = self(),
            Ref = make_ref(),
            {Pid, MRef} = spawn_monitor(fun() ->
                Self ! {Ref, try apply(M, F, []) catch Class:Reason -> {crashed, Class, Reason} end}
            end),
            Timeout = maps:get(health_timeout_ms, Cfg),
            receive
                {Ref, Result} ->
                    erlang:demonitor(MRef, [flush]),
                    case Result of
                        ok -> [];
                        true -> [];
                        {crashed, Class, Reason} -> [{health_check_crashed, {Class, Reason}}];
                        Other -> [{health_check_failed, Other}]
                    end;
                {'DOWN', MRef, process, Pid, Why} ->
                    [{health_check_crashed, Why}]
            after Timeout ->
                exit(Pid, kill),
                erlang:demonitor(MRef, [flush]),
                receive {Ref, _} -> ok after 0 -> ok end,
                [{health_check_timeout, Timeout}]
            end
    end.

report(#{pre_count := PreCount, pre_pids := PrePids, downs := Downs, counter := Counter,
         restarts := Restarts, started := Started}) ->
    #{
        pre_count => PreCount,
        alive => length([P || P <- PrePids, is_process_alive(P)]),
        exits => length(Downs),
        abnormal_exits => length([D || {_, R} = D <- Downs, abnormal(R)]),
        error_reports => atomics:get(Counter, 1),
        supervisor_restarts => length(ets:lookup(Restarts, restart)),
        elapsed_ms => erlang:monotonic_time(millisecond) - Started
    }.

%% ---------------------------------------------------------------------
%% Migrating connection processes `release_handler` can't see.
%%
%% `release_handler` only suspends and `code_change`s processes reachable
%% through a *started OTP application's* supervision tree
%% (`release_handler_1:get_supervised_procs/0` walks application
%% masters). A process tree started by a plain `main` function - which is
%% exactly how a `gleam export erlang-shipment` release starts its own
%% supervisors - is invisible to it: the new code gets loaded, but the
%% processes never get their `code_change/3` call, and their first
%% message on the new code hits an old-shaped state. So the agent does
%% that part itself, with the same `sys` calls `release_handler` uses,
%% for every connection process (as named by the app's `connections`
%% function) that `release_handler` won't handle.
%% ---------------------------------------------------------------------

%% The subset of `Pids` `release_handler` will not migrate itself.
unmanaged(Pids) ->
    Managed = try [P || {_, _, P, _} <- release_handler_1:get_supervised_procs(), is_pid(P)]
              catch _:_ -> []
              end,
    Set = sets:from_list(Managed),
    [P || P <- Pids, not sets:is_element(P, Set)].

%% `[{Mod, Extra}]` for every `{code_change, up, ...}` the relup performs
%% when upgrading from `CurVsn`.
code_change_mods(RelupFile, CurVsn) ->
    case file:consult(RelupFile) of
        {ok, [{_New, UpFrom, _Down}]} ->
            case lists:keyfind(CurVsn, 1, UpFrom) of
                {CurVsn, _, Instrs} ->
                    lists:usort(lists:flatmap(fun
                        ({code_change, up, Mods}) -> Mods;
                        ({code_change, Mods}) -> Mods;
                        (_) -> []
                    end, Instrs));
                false -> []
            end;
        _ -> []
    end.

module_vsn(Mod) ->
    try proplists:get_value(vsn, Mod:module_info(attributes))
    catch _:_ -> undefined
    end.

%% Suspends every pid (in parallel) or none: -> {ok, Pids} | {error, Stuck}.
%% On failure everything that did suspend is resumed first.
suspend([], _Timeout) -> {ok, []};
suspend(Pids, Timeout) ->
    Results = par(fun(P) -> try sys:suspend(P, Timeout) of ok -> ok catch _:_ -> stuck end end,
                  Pids, Timeout + 2000),
    Suspended = [P || {P, ok} <- Results],
    case length(Suspended) =:= length(Pids) of
        true -> {ok, Pids};
        false ->
            resume(Suspended),
            {error, [P || P <- Pids, not lists:member(P, Suspended)]}
    end.

resume(Pids) ->
    par(fun(P) -> try sys:resume(P, 5000) catch _:_ -> ok end end, Pids, 7000),
    ok.

%% `sys:get_status/2` reports the *behaviour* module (`gen_server`), not the
%% callback module - the callback module is what `proc_lib` recorded as the
%% process`s initial call (`{Mod, init, 1}` for gen_server/gen_statem).
callback_module(Pid) ->
    try proc_lib:translate_initial_call(Pid) of
        {Mod, _F, _A} when is_atom(Mod) -> Mod;
        _ -> undefined
    catch _:_ -> undefined
    end.

%% Runs `sys:change_code/5` on each (suspended) pid whose callback module
%% is one of `Mods` (`[{Mod, Extra}]`). `Vsns` maps `Mod -> Vsn` to hand
%% `code_change/3` (the *old* module version for an upgrade, `{down,
%% NewVsn}` for a downgrade). -> {ok, Migrated} | {failed, Failures, Migrated}.
migrate(Pids, Mods, Vsns, Timeout) ->
    Results = par(fun(P) ->
        case callback_module(P) of
            undefined -> skipped;
            Mod ->
                case lists:keyfind(Mod, 1, Mods) of
                    {Mod, Extra} ->
                        Vsn = proplists:get_value(Mod, Vsns),
                        case sys:change_code(P, Mod, Vsn, Extra, Timeout) of
                            ok -> migrated;
                            {error, R} -> {failed, R}
                        end;
                    false -> skipped
                end
        end
    end, Pids, Timeout + 5000),
    Migrated = [P || {P, migrated} <- Results],
    Failures = [{P, R} || {P, {failed, R}} <- Results],
    case Failures of
        [] -> {ok, Migrated};
        _ -> {failed, Failures, Migrated}
    end.

%% Pids that are alive but not answering / still suspended.
frozen(Pids, Timeout) ->
    Alive = [P || P <- Pids, is_process_alive(P)],
    Results = par(fun(P) ->
        try sys:get_status(P, Timeout) of
            {status, _, _, [_, suspended | _]} -> frozen;
            _ -> ok
        catch _:_ -> frozen
        end
    end, Alive, Timeout + 2000),
    [P || {P, frozen} <- Results].

%% Run `Fun` over `Items` in parallel processes; -> [{Item, Result}].
par(Fun, Items, Timeout) ->
    Self = self(),
    Ref = make_ref(),
    lists:foreach(fun(I) -> spawn(fun() -> Self ! {Ref, I, Fun(I)} end) end, Items),
    par_collect(Ref, length(Items), erlang:monotonic_time(millisecond) + Timeout, []).

par_collect(_Ref, 0, _Deadline, Acc) -> Acc;
par_collect(Ref, N, Deadline, Acc) ->
    Left = max(0, Deadline - erlang:monotonic_time(millisecond)),
    receive {Ref, I, R} -> par_collect(Ref, N - 1, Deadline, [{I, R} | Acc])
    after Left -> Acc
    end.

%% Like suspend/2 but keeps whatever suspended - used on the rollback
%% path, where "some connections could not be suspended" must not stop
%% the rollback itself.
suspend_best_effort([], _Timeout) -> [];
suspend_best_effort(Pids, Timeout) ->
    Results = par(fun(P) -> try sys:suspend(P, Timeout) of ok -> ok catch _:_ -> stuck end end,
                  Pids, Timeout + 2000),
    [P || {P, ok} <- Results].
