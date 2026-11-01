%% Ground-truth check for the guest observe agent: runs the sampler on a node
%% with known contents and compares what it reports with what the standard
%% tools read from the same node at the same moment -
%%
%%   * `recon` (the library `observer_cli` is built on): proc_count/2 for the
%%     process rankings, proc_window/3 for reduction rates;
%%   * `observer_backend:sys_info/0` (the data source of the `observer` GUI's
%%     System tab; the GUI itself only renders it and needs wx and a display,
%%     which a headless node does not have);
%%   * the primitives themselves (`erlang:memory/0`, `process_info/2`,
%%     `supervisor:which_children/1`) for the supervision tree.
%%
%% Run through scripts/verify-observe.sh, which fetches recon, compiles this
%% and the guest agent, and calls `verify_observe:main/0`. The comparisons are
%% exact where the fixture makes them exact (mailboxes, tree shape, who the
%% heaviest processes are) and within a stated tolerance where a live node
%% drifts between two readings (memory, rates). The tolerances are the
%% `?TOL_*` constants below; docs/node-observability.md says why each is what
%% it is.
-module(verify_observe).

-export([main/0]).
-export([init/1, start/2, stop/1, handle_call/3, handle_cast/2, handle_info/2]).

%% Relative tolerances.
-define(TOL_MEMORY_TOTAL, 0.05).
-define(TOL_MEMORY_PROCESSES, 0.10).
-define(TOL_MEMORY_STABLE, 0.02).     % atom, code, ets: nothing is allocating them
-define(TOL_MEMORY_BINARY_OF_TOTAL, 0.005). % binary memory is churned by sampling itself
-define(TOL_PROCESS_MEMORY, 0.05).    % a heavy process between two reads
-define(TOL_RATE, 0.30).              % reductions/second, two windows ~1 s apart
-define(PROCESS_COUNT_SLACK, 5).      % the agent's own short-lived helpers

%% ---------------------------------------------------------------- driver

main() ->
    Results = try run() catch C:R:S ->
                  io:format("verification crashed: ~p:~p~n~p~n", [C, R, S]),
                  [{crash, false, io_lib:format("~p", [R])}]
              end,
    Failed = [N || {N, false, _} <- Results],
    io:format("~n~B checks, ~B failed~n", [length(Results), length(Failed)]),
    halt(case Failed of [] -> 0; _ -> 1 end).

run() ->
    Fixture = fixture(),
    %% Two samples a second apart, so the second has reduction rates; a
    %% recon window runs across the interval for the rates' ground truth.
    {ok, _} = gooey_observe_agent:start(#{listen => false, interval_ms => 0}),
    {ok, _, _} = gooey_observe_agent:sample_now(),
    Window = spawn_window(),
    timer:sleep(1000),
    {ok, _, Bin} = gooey_observe_agent:sample_now(),
    Snap = json:decode(Bin),
    %% Ground truth read straight after the sample.
    Truth = truth(),
    WindowResult = await_window(Window),
    gooey_observe_agent:stop(),

    header("node-wide numbers"),
    R1 = node_numbers(Snap, Truth),
    header("who the heaviest processes are"),
    R2 = rankings(Snap, Truth, Fixture),
    header("reduction rates"),
    R3 = rates(Snap, WindowResult, Fixture),
    header("supervision tree"),
    R4 = tree(Snap, Fixture),
    cleanup(Fixture),
    R1 ++ R2 ++ R3 ++ R4.

header(Text) -> io:format("~n== ~s~n", [Text]).

report(Name, Ok, Detail) ->
    io:format("  [~s] ~s - ~s~n", [case Ok of true -> "ok  "; false -> "FAIL" end,
                                    Name, Detail]),
    {Name, Ok, Detail}.

%% --------------------------------------------------------------- fixture

%% A node with known contents:
%%  - ten processes holding distinct, large heaps (the memory ranking),
%%  - five suspended gen_servers with exact mailboxes (the mailbox ranking),
%%  - three busy processes working at different rates (the rate ranking),
%%  - a real application with a known supervision tree,
%%  - a few hundred idle processes.
fixture() ->
    Heavy = [begin
                 Words = 300000 + N * 200000,
                 Pid = spawn(fun() ->
                                     Data = lists:seq(1, Words),
                                     receive stop -> length(Data) end
                             end),
                 {Pid, Words}
             end || N <- lists:seq(1, 10)],
    Boxes = [begin
                 {ok, Pid} = gen_server:start(?MODULE, worker, []),
                 ok = sys:suspend(Pid),
                 [Pid ! {fill, I} || I <- lists:seq(1, Size)],
                 {Pid, Size}
             end || Size <- [900, 700, 500, 300, 200]],
    Busy = [{spawn(fun() -> busy(SleepMs) end), SleepMs} || SleepMs <- [0, 5, 40]],
    Idle = [spawn(fun() -> receive stop -> ok end end) || _ <- lists:seq(1, 300)],
    ok = application:load({application, verify_app,
                           [{description, "observe verification fixture"},
                            {vsn, "1"}, {modules, [verify_observe]},
                            {registered, []}, {applications, [kernel, stdlib]},
                            {mod, {verify_observe, []}}]}),
    ok = application:start(verify_app),
    timer:sleep(300),
    erlang:garbage_collect(),
    #{heavy => Heavy, boxes => Boxes, busy => Busy, idle => Idle}.

busy(SleepMs) ->
    lists:foreach(fun(X) -> X * X end, lists:seq(1, 2000)),
    case SleepMs of 0 -> ok; _ -> timer:sleep(SleepMs) end,
    busy(SleepMs).

cleanup(#{heavy := Heavy, boxes := Boxes, busy := Busy, idle := Idle}) ->
    application:stop(verify_app),
    [P ! stop || {P, _} <- Heavy],
    [P ! stop || P <- Idle],
    [begin sys:resume(P), exit(P, kill) end || {P, _} <- Boxes],
    [exit(P, kill) || {P, _} <- Busy],
    ok.

%% The application: verify_top -> {w1, w2, verify_sub -> {a, b, c}}.
start(_Type, _Args) ->
    supervisor:start_link({local, verify_top}, ?MODULE, {sup, top}).

stop(_State) -> ok.

init(worker) -> {ok, #{}};
init({sup, top}) ->
    {ok, {#{strategy => one_for_one, intensity => 5, period => 10},
          [worker(w1), worker(w2),
           #{id => verify_sub,
             start => {supervisor, start_link, [?MODULE, {sup, sub}]},
             type => supervisor, modules => [verify_observe]}]}};
init({sup, sub}) ->
    {ok, {#{strategy => one_for_one, intensity => 5, period => 10},
          [worker(a), worker(b), worker(c)]}}.

worker(Id) ->
    #{id => Id, start => {gen_server, start_link, [?MODULE, worker, []]},
      type => worker, modules => [verify_observe]}.

handle_call(_, _, S) -> {reply, ok, S}.
handle_cast(_, S) -> {noreply, S}.
handle_info(_, S) -> {noreply, S}.

%% ---------------------------------------------------------- ground truth

truth() ->
    #{memory => maps:from_list(erlang:memory()),
      process_count => erlang:system_info(process_count),
      observer => maps:from_list(observer_backend:sys_info()),
      recon_memory => recon:proc_count(memory, 10),
      recon_queue => recon:proc_count(message_queue_len, 10),
      recon_reductions => recon:proc_count(reductions, 10)}.

%% recon:proc_window blocks for the whole window, so it runs in a process.
spawn_window() ->
    Self = self(),
    spawn(fun() -> Self ! {window, recon:proc_window(reductions, 10, 1000)} end).

await_window(_Pid) ->
    receive {window, W} -> W after 10000 -> [] end.

%% ------------------------------------------------------------ comparisons

node_numbers(Snap, Truth) ->
    Mem = maps:get(<<"memory">>, Snap),
    TruthMem = maps:get(memory, Truth),
    Cat = fun(Name, Key, Tol) ->
                  Got = maps:get(Key, Mem),
                  Want = maps:get(binary_to_atom(Key), TruthMem),
                  rel(Name, Got, Want, Tol)
          end,
    Observer = maps:get(observer, Truth),
    Count = maps:get(<<"process_count">>, Snap),
    [Cat("memory.total vs erlang:memory(total)", <<"total">>, ?TOL_MEMORY_TOTAL),
     Cat("memory.processes", <<"processes">>, ?TOL_MEMORY_PROCESSES),
     Cat("memory.atom", <<"atom">>, ?TOL_MEMORY_STABLE),
     Cat("memory.code", <<"code">>, ?TOL_MEMORY_STABLE),
     Cat("memory.ets", <<"ets">>, ?TOL_MEMORY_STABLE),
     binary_memory(Mem, TruthMem),
     within("process_count vs erlang:system_info(process_count)", Count,
            maps:get(process_count, Truth), ?PROCESS_COUNT_SLACK),
     within("process_count vs observer_backend:sys_info()", Count,
            proplists:get_value(process_count, maps:to_list(Observer)),
            ?PROCESS_COUNT_SLACK),
     exact("process_limit vs observer_backend",
           maps:get(<<"process_limit">>, maps:get(<<"system">>, Snap)),
           proplists:get_value(process_limit, maps:to_list(Observer))),
     exact("schedulers_online vs observer_backend",
           maps:get(<<"schedulers_online">>, maps:get(<<"system">>, Snap)),
           proplists:get_value(schedulers_online, maps:to_list(Observer),
                               erlang:system_info(schedulers_online)))].

%% Reference-counted binaries come and go as the agent encodes and sends its
%% own snapshot, so on a small number the relative error is meaningless; what
%% matters is that the difference is negligible against the node's memory.
binary_memory(Mem, TruthMem) ->
    Got = maps:get(<<"binary">>, Mem),
    Want = maps:get(binary, TruthMem),
    Total = maps:get(total, TruthMem),
    report(io_lib:format("memory.binary within ~.1f% of total memory",
                         [?TOL_MEMORY_BINARY_OF_TOTAL * 100]),
           abs(Got - Want) =< ?TOL_MEMORY_BINARY_OF_TOTAL * Total,
           io_lib:format("agent ~B, node ~B (difference ~.3f% of total)",
                         [Got, Want, 100 * abs(Got - Want) / Total])).

rankings(Snap, Truth, #{heavy := Heavy, boxes := Boxes}) ->
    Top = maps:get(<<"top">>, Snap),
    %% Memory: the ten fixture heaps are the ten heaviest processes; their
    %% order and sizes must agree with recon's.
    OurMem = [{maps:get(<<"pid">>, P), maps:get(<<"memory">>, P)}
              || P <- maps:get(<<"memory">>, Top)],
    ReconMem = [{bin(Pid), M} || {Pid, M, _} <- maps:get(recon_memory, Truth)],
    HeavyPids = [bin(P) || {P, _} <- lists:reverse(lists:keysort(2, Heavy))],
    MemPidsOk = [P || {P, _} <- OurMem] =:= [P || {P, _} <- ReconMem],
    MemFixtureOk = [P || {P, _} <- OurMem] =:= HeavyPids,
    SizeOk = lists:all(fun({{_, A}, {_, B}}) -> close(A, B, ?TOL_PROCESS_MEMORY) end,
                       lists:zip(OurMem, ReconMem)),
    %% Mailboxes: exact, process by process.
    OurQ = [{maps:get(<<"pid">>, P), maps:get(<<"message_queue_len">>, P)}
            || P <- lists:sublist(maps:get(<<"message_queue_len">>, Top), 5)],
    ReconQ = [{bin(Pid), N} || {Pid, N, _} <- lists:sublist(maps:get(recon_queue, Truth), 5)],
    FixtureQ = [{bin(P), N} || {P, N} <- Boxes],
    %% Cumulative reductions: the top few agree (the busy loops lead).
    OurRed = [maps:get(<<"pid">>, P) || P <- maps:get(<<"reductions">>, Top)],
    ReconRed = [bin(Pid) || {Pid, _, _} <- maps:get(recon_reductions, Truth)],
    Overlap = length([P || P <- OurRed, lists:member(P, ReconRed)]),
    [report("top 10 by memory: same processes, same order as recon:proc_count(memory, 10)",
            MemPidsOk, io_lib:format("~p", [[P || {P, _} <- OurMem]])),
     report("top 10 by memory: they are the ten fixture heaps, largest first",
            MemFixtureOk, ""),
     report(io_lib:format("top 10 by memory: sizes within ~B% of recon's",
                          [round(?TOL_PROCESS_MEMORY * 100)]),
            SizeOk, io_lib:format("~p vs ~p", [[M || {_, M} <- OurMem],
                                                [M || {_, M} <- ReconMem]])),
     report("top 5 mailboxes: same processes and exact lengths as recon:proc_count(message_queue_len, 5)",
            OurQ =:= ReconQ, io_lib:format("~p", [[N || {_, N} <- OurQ]])),
     report("top 5 mailboxes: they are the suspended fixtures, with the lengths we filled",
            OurQ =:= FixtureQ, io_lib:format("~p", [[N || {_, N} <- FixtureQ]])),
     report("top 10 by cumulative reductions: at least 8 of 10 shared with recon",
            Overlap >= 8, io_lib:format("~B of 10", [Overlap]))].

%% Rates: the second sample's per-process reductions since the first, divided
%% by the time between them, against recon's window over the same second.
rates(Snap, Window, #{busy := Busy}) ->
    Top = maps:get(<<"top">>, Snap),
    Interval = maps:get(<<"interval_ms">>, maps:get(<<"reductions">>, Snap)) / 1000,
    Ours = [{maps:get(<<"pid">>, P), maps:get(<<"reductions_delta">>, P) / Interval}
            || P <- maps:get(<<"reductions_rate">>, Top)],
    Theirs = [{bin(Pid), R / 1.0} || {Pid, R, _} <- Window],
    BusyPids = [bin(P) || {P, _} <- Busy],
    OurBusy = [P || {P, _} <- Ours, lists:member(P, BusyPids)],
    TheirBusy = [P || {P, _} <- Theirs, lists:member(P, BusyPids)],
    PerPid = [begin
                  Got = proplists:get_value(P, Ours),
                  Want = proplists:get_value(P, Theirs),
                  {P, Got, Want}
              end || P <- BusyPids],
    Close = [close(G, W, ?TOL_RATE) || {_, G, W} <- PerPid,
                                       is_number(G), is_number(W)],
    [report("the three busy loops are the top three by rate, in the order recon's window ranks them",
            OurBusy =:= TheirBusy andalso length(OurBusy) =:= 3,
            io_lib:format("~p", [OurBusy])),
     report(io_lib:format("their rates are within ~B% of recon's (reductions/s)",
                          [round(?TOL_RATE * 100)]),
            length(Close) =:= 3 andalso lists:all(fun(X) -> X end, Close),
            io_lib:format("~p", [[{round(G), round(W)} || {_, G, W} <- PerPid,
                                                           is_number(G), is_number(W)]]))].

tree(Snap, _Fixture) ->
    Tree = maps:get(<<"tree">>, Snap),
    Apps = maps:get(<<"apps">>, Tree),
    Ours = [{maps:get(<<"app">>, A), shape_json(maps:get(<<"root">>, A))} || A <- Apps],
    %% Ground truth: walk the same way a human would, with the OTP calls.
    Truth = [{atom_to_binary(App), shape_truth(App)}
             || {App, _, _} <- lists:sort(application:which_applications())],
    Fixture = proplists:get_value(<<"verify_app">>, Ours),
    FixtureWant =
        {<<"verify_observe">>, <<"supervisor">>, <<"running">>,
         lists:sort([{<<"w1">>, <<"worker">>, <<"running">>, []},
                     {<<"w2">>, <<"worker">>, <<"running">>, []},
                     {<<"verify_sub">>, <<"supervisor">>, <<"running">>,
                      lists:sort([{<<"a">>, <<"worker">>, <<"running">>, []},
                                  {<<"b">>, <<"worker">>, <<"running">>, []},
                                  {<<"c">>, <<"worker">>, <<"running">>, []}])}])},
    Same = [A || {A, S} <- Ours, proplists:get_value(A, Truth) =:= S],
    [report("the fixture application's tree is exactly the one we built",
            Fixture =:= FixtureWant,
            case Fixture =:= FixtureWant of
                true -> "";
                false -> io_lib:format("got ~p", [Fixture])
            end),
     report("every application's tree has the shape an independent walk finds",
            length(Same) =:= length(Truth),
            io_lib:format("~B of ~B applications", [length(Same), length(Truth)])),
     report("no application is missing from the snapshot",
            lists:sort([A || {A, _} <- Ours]) =:= lists:sort([A || {A, _} <- Truth]),
            "")].

%% {Id, Type, State, SortedChildren}
shape_json(null) -> null;
shape_json(#{<<"id">> := Id, <<"type">> := T, <<"state">> := S} = N) ->
    {Id, T, S, lists:sort([shape_json(C) || C <- maps:get(<<"children">>, N, [])])}.

shape_truth(App) ->
    case application_controller:get_master(App) of
        Master when is_pid(Master) ->
            case application_master:get_child(Master) of
                {Pid, Name} when is_pid(Pid) ->
                    shape_proc(iolist_to_binary(io_lib:format("~0p", [Name])),
                               Pid, undefined);
                _ -> null
            end;
        _ -> null
    end.

shape_proc(Id, Pid, Type) ->
    IsSup = Type =:= supervisor orelse
            (Type =:= undefined andalso
             element(1, proc_lib:translate_initial_call(Pid)) =:= supervisor),
    Children = case IsSup of
                   true ->
                       [shape_child(C) || C <- supervisor:which_children(Pid)];
                   false -> []
               end,
    {Id, case IsSup of true -> <<"supervisor">>; false -> <<"worker">> end,
     <<"running">>, lists:sort(Children)}.

shape_child({Id, Pid, Type, _}) when is_pid(Pid) ->
    shape_proc(iolist_to_binary(io_lib:format("~0p", [Id])), Pid, Type);
shape_child({Id, restarting, Type, _}) ->
    {iolist_to_binary(io_lib:format("~0p", [Id])), atom_to_binary(Type),
     <<"restarting">>, []};
shape_child({Id, undefined, Type, _}) ->
    {iolist_to_binary(io_lib:format("~0p", [Id])), atom_to_binary(Type),
     <<"undefined">>, []}.

%% --------------------------------------------------------------- helpers

bin(Pid) -> iolist_to_binary(io_lib:format("~0p", [Pid])).

close(A, B, Tol) when is_number(A), is_number(B) ->
    abs(A - B) =< Tol * max(abs(B), 1).

rel(Name, Got, Want, Tol) ->
    report(io_lib:format("~s within ~B%", [Name, round(Tol * 100)]),
           close(Got, Want, Tol),
           io_lib:format("agent ~B, node ~B (~.2f%)",
                         [Got, Want, 100 * abs(Got - Want) / max(Want, 1)])).

within(Name, Got, Want, Slack) when is_integer(Got), is_integer(Want) ->
    report(io_lib:format("~s within ~B", [Name, Slack]),
           abs(Got - Want) =< Slack,
           io_lib:format("agent ~B, node ~B", [Got, Want]));
within(Name, Got, Want, _) ->
    report(Name, false, io_lib:format("agent ~p, node ~p", [Got, Want])).

exact(Name, Got, Want) ->
    report(Name, Got =:= Want, io_lib:format("agent ~p, node ~p", [Got, Want])).
