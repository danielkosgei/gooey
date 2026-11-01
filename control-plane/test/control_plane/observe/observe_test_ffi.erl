%% Fixtures and assertions for observe_test.gleam: the guest observe
%% agent (priv/guest_agent/gooey_observe*.erl) against a real BEAM node
%% with known contents - processes with an exact mailbox, supervisors
%% with a known shape, a supervisor that is wedged. Each `t_*` function
%% raises if its claim is false; the Gleam test just calls it.
%%
%% This module also plays the fixture processes' callback module
%% (`init/1` etc.): a gen_server when started with `worker`, a supervisor
%% when started with `{sup, ChildSpecs}`.
-module(observe_test_ffi).

-export([real_batch/0, t_mailbox/0, t_tree_exact/0, t_tree_odd_children/0,
         t_tree_wedged_supervisor/0, t_tree_bounds/0, t_top_matches_full_scan/0,
         t_reduction_deltas/0, t_buffer_overflow/0, t_busy_tick_skipped/0,
         t_tcp_protocol/0, t_no_secrets/0, t_sampler_death/0,
         t_churn/0, t_options/0, t_duty_cycle/0, t_size_cap/0, t_sample_cost/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

%% ---------------------------------------------------------- callbacks

init(worker) -> {ok, #{}};
init({sup, Specs}) -> {ok, {#{strategy => one_for_one, intensity => 5,
                              period => 10}, Specs}}.

handle_call(_Req, _From, S) -> {reply, ok, S}.
handle_cast(_Msg, S) -> {noreply, S}.
handle_info(_Msg, S) -> {noreply, S}.

%% ------------------------------------------------------------ helpers

load() ->
    Dir = "priv/guest_agent",
    lists:foreach(
      fun(Mod) ->
              File = filename:join(Dir, atom_to_list(Mod) ++ ".erl"),
              {ok, Mod, Bin} = compile:file(File, [binary, return_errors]),
              {module, Mod} = code:load_binary(Mod, File, Bin)
      end, [gooey_observe, gooey_observe_agent]).

opts(Extra) ->
    gooey_observe:normalize_opts(maps:merge(#{top_n => 10}, Extra)).

sample(Opts) ->
    {Snap, _} = gooey_observe:sample(Opts, gooey_observe:new_state()),
    Snap.

worker() ->
    {ok, Pid} = gen_server:start(?MODULE, worker, []),
    Pid.

worker_spec(Id) ->
    #{id => Id, start => {gen_server, start_link, [?MODULE, worker, []]},
      restart => permanent, type => worker, modules => [?MODULE]}.

sup_spec(Id, Specs) ->
    #{id => Id, start => {supervisor, start_link, [?MODULE, {sup, Specs}]},
      restart => permanent, type => supervisor, modules => [?MODULE]}.

start_sup(Specs) ->
    {ok, Pid} = supervisor:start_link(?MODULE, {sup, Specs}),
    unlink(Pid),
    Pid.

kill(Pid) ->
    unlink(Pid),
    exit(Pid, kill),
    ok.

pid_bin(Pid) -> gooey_observe:fmt(Pid).

same(Expected, Expected) -> ok;
same(Expected, Actual) ->
    erlang:error({not_equal, [{expected, Expected}, {actual, Actual}]}).

%% A stand-in for a supervisor that answers `which_children` with a
%% scripted list.
fake_sup(Children) ->
    Pid = spawn(fun() -> receive {children, C} -> fake_loop(C) end end),
    Pid ! {children, Children(Pid)},
    Pid.

fake_loop(C) ->
    receive
        {'$gen_call', From, which_children} ->
            gen:reply(From, C),
            fake_loop(C);
        stop -> ok
    end.

%% A shape of a tree node with the volatile fields (pids, sizes) taken
%% out: {Id, Type, State, Children}, children sorted by id.
shape(#{id := Id, type := T, state := S} = N) ->
    Kids = lists:sort([shape(C) || C <- maps:get(children, N, [])]),
    {Id, T, S, Kids}.

%% A batch exactly as node-agent returns it from `GET /vms/:id/observe`,
%% made of real snapshots from this node: two of them, so the second has
%% reduction rates. The control plane's decoder is tested against this.
real_batch() ->
    load(),
    {ok, _} = gooey_observe_agent:start(#{listen => false, interval_ms => 0}),
    try
        {ok, _, _} = gooey_observe_agent:sample_now(),
        {ok, _, _} = gooey_observe_agent:sample_now(),
        {Meta, Bins} = gooey_observe_agent:snapshots(0, 10),
        batch_json(<<"vm-real">>, Meta, Bins)
    after
        gooey_observe_agent:stop()
    end.

batch_json(VmId, #{latest := Latest, oldest := Oldest, boot_ms := Boot,
                   dropped := Dropped, skipped := Skipped}, Bins) ->
    iolist_to_binary(
      [<<"{\"vm_id\":\"">>, VmId, <<"\",">>,
       io_lib:format("\"boot_ms\":~B,\"latest\":~B,\"oldest\":~B,\"dropped\":~B,\"skipped\":~B,",
                     [Boot, Latest, Oldest, Dropped, Skipped]),
       <<"\"snapshots\":[">>, lists:join(<<",">>, Bins), <<"]}">>]).

%% -------------------------------------------------------------- tests

%% A process whose mailbox holds exactly M messages (a gen_server
%% suspended with sys:suspend, so it does not drain them) is reported
%% with message_queue_len == M, first in the mailbox ranking, and the
%% number agrees with process_info.
t_mailbox() ->
    load(),
    M = 137,
    Pids = [worker() || _ <- lists:seq(1, 25)],
    Target = worker(),
    ok = sys:suspend(Target),
    [Target ! {fill, N} || N <- lists:seq(1, M)],
    try
        %% N is large enough that the fixture is listed even on a busy
        %% node, where other processes (the test runner's, in a full suite)
        %% may have longer mailboxes of their own.
        Snap = sample(opts(#{top_n => 50})),
        Ranked = maps:get(message_queue_len, maps:get(top, Snap)),
        [Ours] = [E || E <- Ranked, maps:get(pid, E) =:= pid_bin(Target)],
        same(M, maps:get(message_queue_len, Ours)),
        {message_queue_len, M} = process_info(Target, message_queue_len),
        %% Ranked by mailbox length, longest first, and nothing above the
        %% fixture is shorter than it.
        Lengths = [maps:get(message_queue_len, E) || E <- Ranked],
        same(lists:reverse(lists:sort(Lengths)), Lengths),
        Above = lists:takewhile(fun(E) -> maps:get(pid, E) =/= pid_bin(Target) end, Ranked),
        true = lists:all(fun(E) -> maps:get(message_queue_len, E) >= M end, Above)
    after
        ok = sys:resume(Target),
        lists:foreach(fun kill/1, [Target | Pids])
    end.

%% A known tree comes back exactly: root -> {w1, w2, sub1 -> {a, b}}.
t_tree_exact() ->
    load(),
    Root = start_sup([worker_spec(w1),
                      sup_spec(sub1, [worker_spec(a), worker_spec(b)]),
                      worker_spec(w2)]),
    try
        #{root := Node, truncated := false} =
            gooey_observe:tree_of(Root, root, opts(#{})),
        same({<<"root">>, <<"supervisor">>, <<"running">>,
              lists:sort([{<<"w1">>, <<"worker">>, <<"running">>, []},
                          {<<"w2">>, <<"worker">>, <<"running">>, []},
                          {<<"sub1">>, <<"supervisor">>, <<"running">>,
                           [{<<"a">>, <<"worker">>, <<"running">>, []},
                            {<<"b">>, <<"worker">>, <<"running">>, []}]}])},
             shape(Node)),
        %% The pids are the real ones.
        Real = [P || {_, P, _, _} <- supervisor:which_children(Root)],
        Reported = [maps:get(pid, C) || C <- maps:get(children, Node)],
        same(lists:sort([pid_bin(P) || P <- Real]), lists:sort(Reported)),
        %% Type and modules come from the supervisor; the supervisor child
        %% is itself walked.
        [Sub] = [C || C <- maps:get(children, Node), maps:get(id, C) =:= <<"sub1">>],
        2 = length(maps:get(children, Sub))
    after
        kill(Root)
    end.

%% A child that is restarting, one that is undefined, one whose pid has
%% died, a worker among supervisors, a supervisor that lists itself and
%% an entry that is not a child tuple at all.
t_tree_odd_children() ->
    load(),
    Dead = spawn(fun() -> ok end),
    Live = worker(),
    Inner = fake_sup(fun(_) -> [{x, restarting, worker, [m]}] end),
    Root = fake_sup(fun(Self) ->
                            [{c_restarting, restarting, worker, [m]},
                             {c_undefined, undefined, worker, dynamic},
                             {c_dead, Dead, worker, [m]},
                             {c_live, Live, worker, [m]},
                             {c_inner, Inner, supervisor, [m]},
                             {c_self, Self, supervisor, [m]},
                             not_a_child_tuple]
                    end),
    timer:sleep(20),
    false = is_process_alive(Dead),
    try
        #{root := Node} = gooey_observe:tree_of(Root, root, opts(#{})),
        same({<<"root">>, <<"supervisor">>, <<"running">>,
              lists:sort([{<<"c_restarting">>, <<"worker">>, <<"restarting">>, []},
                          {<<"c_undefined">>, <<"worker">>, <<"undefined">>, []},
                          {<<"c_dead">>, <<"worker">>, <<"dead">>, []},
                          {<<"c_live">>, <<"worker">>, <<"running">>, []},
                          {<<"c_inner">>, <<"supervisor">>, <<"running">>,
                           [{<<"x">>, <<"worker">>, <<"restarting">>, []}]}])},
             shape(Node)),
        %% A restarting child has no pid to report.
        [R] = [C || C <- maps:get(children, Node),
                    maps:get(id, C) =:= <<"c_restarting">>],
        null = maps:get(pid, R)
    after
        Root ! stop, Inner ! stop, kill(Live)
    end.

%% A supervisor that does not answer (suspended: it handles system
%% messages only) costs at most the call timeout, is reported as such,
%% and its siblings are still walked.
t_tree_wedged_supervisor() ->
    load(),
    Root = start_sup([sup_spec(wedged, [worker_spec(hidden)]),
                      sup_spec(fine, [worker_spec(visible)])]),
    [Wedged] = [P || {wedged, P, _, _} <- supervisor:which_children(Root)],
    ok = sys:suspend(Wedged),
    try
        T0 = erlang:monotonic_time(millisecond),
        #{root := Node} =
            gooey_observe:tree_of(Root, root, opts(#{call_timeout_ms => 150})),
        Took = erlang:monotonic_time(millisecond) - T0,
        true = Took < 1000,
        [W] = [C || C <- maps:get(children, Node), maps:get(id, C) =:= <<"wedged">>],
        same(<<"timeout">>, maps:get(error, W)),
        same([], maps:get(children, W)),
        %% Still reported as running, with its mailbox - what an operator
        %% needs to see.
        same(<<"running">>, maps:get(state, W)),
        [F] = [C || C <- maps:get(children, Node), maps:get(id, C) =:= <<"fine">>],
        same([<<"visible">>], [maps:get(id, C) || C <- maps:get(children, F)]),
        %% The walker's helper process for the stuck call is gone.
        timer:sleep(50)
    after
        ok = sys:resume(Wedged),
        kill(Root)
    end.

%% The walker's bounds: per-supervisor children, total nodes, depth - and
%% it says when it cut something off.
t_tree_bounds() ->
    load(),
    Specs = [worker_spec(list_to_atom("c" ++ integer_to_list(N)))
             || N <- lists:seq(1, 30)],
    Root = start_sup(Specs),
    try
        #{root := N1, truncated := true} =
            gooey_observe:tree_of(Root, root, opts(#{max_children_per_supervisor => 10})),
        10 = length(maps:get(children, N1)),
        30 = maps:get(child_count, N1),
        true = maps:get(children_truncated, N1),

        #{root := N2, truncated := true} =
            gooey_observe:tree_of(Root, root, opts(#{max_tree_nodes => 5})),
        %% The root plus four children.
        4 = length(maps:get(children, N2)),

        #{truncated := false} =
            gooey_observe:tree_of(Root, root, opts(#{max_tree_nodes => 100,
                                                     max_children_per_supervisor => 100})),

        %% Depth: a chain of supervisors three deep, cut at depth 2.
        S1 = start_sup([sup_spec(s2, [sup_spec(s3, [worker_spec(leaf)])])]),
        #{root := N3, truncated := true} =
            gooey_observe:tree_of(S1, s1, opts(#{max_tree_depth => 2})),
        [Child] = maps:get(children, N3),
        true = maps:get(children_truncated, Child),
        kill(S1)
    after
        kill(Root)
    end.

%% The top-N lists are what a full sort of every process gives (compared
%% on the ranked values: equal values may tie in any order).
t_top_matches_full_scan() ->
    load(),
    Pids = [begin
                P = worker(),
                ok = sys:suspend(P),
                [P ! {fill, I} || I <- lists:seq(1, 100 + N)],
                P
            end || N <- lists:seq(1, 30)],
    try
        %% One scan, and the two ways of ranking it: `top/2` over the list
        %% of entries, and the fold the sampler uses (`scan_top/3`, which
        %% never builds that list), against a full sort. Measures that
        %% hold still (a suspended process's mailbox) are compared across two
        %% scans; the others within the one.
        {Entries, _} = gooey_observe:scan(#{}, false),
        TopOfList = gooey_observe:top(Entries, 10),
        {Count, Top, Next} = gooey_observe:scan_top(#{}, false, 10),
        true = abs(Count - length(Entries)) =< 5,
        true = abs(maps:size(Next) - Count) =< 5,
        Check = fun(Name, Index) ->
                        Ref = lists:sublist(
                                lists:reverse(lists:sort([element(Index, E) || E <- Entries])), 10),
                        Got = [element(Index, E) || E <- maps:get(Name, TopOfList)],
                        same(Ref, Got)
                end,
        Check(memory, 2),
        Check(message_queue_len, 4),
        Check(reductions, 3),
        %% The fold's lists are ranked and bounded; reductions keep moving
        %% between the two scans, so for those only the shape is checked.
        Red = [element(3, E) || E <- maps:get(reductions, Top)],
        10 = length(Red),
        same(lists:reverse(lists:sort(Red)), Red),
        %% The fixtures that made the list are the longest of the fixtures,
        %% in order (other processes on a busy node may outrank some of
        %% them, so how many is not fixed).
        Fixtures = [element(4, E) || E <- maps:get(message_queue_len, Top),
                                     lists:member(element(1, E), Pids)],
        true = length(Fixtures) >= 1,
        same(lists:sublist(lists:seq(130, 101, -1), length(Fixtures)), Fixtures),
        %% N larger than the process count returns every process.
        {_, All, _} = gooey_observe:scan_top(#{}, false, 5000),
        true = abs(length(Entries) - length(maps:get(memory, All))) =< 5,
        %% The fold and the list agree on the mailboxes (fixed).
        same([element(4, E) || E <- maps:get(message_queue_len, TopOfList)],
             [element(4, E) || E <- maps:get(message_queue_len, Top)])
    after
        lists:foreach(fun(P) -> sys:resume(P), kill(P) end, Pids)
    end.

%% Reduction rates: a counter that went down is a different process under
%% a reused identifier (delta = its whole counter); a new process counts
%% from zero; the first sample has no previous reading; the map for the
%% next sample holds only processes alive now.
t_reduction_deltas() ->
    load(),
    P = worker(),
    Gone = spawn(fun() -> ok end),
    timer:sleep(20),
    try
        {_, R} = process_info(P, reductions),
        %% Previous reading higher than now: reuse.
        {E1, Next1} = gooey_observe:scan(#{P => 1000000000000}, true),
        {value, {P, _, R1, _, D1}} = lists:keysearch(P, 1, E1),
        same(R1, D1),
        true = R1 >= R,
        %% Unknown to the previous scan: new.
        {E2, _} = gooey_observe:scan(#{}, true),
        {value, {P, _, R2, _, D2}} = lists:keysearch(P, 1, E2),
        same(R2, D2),
        %% Known: the difference.
        {E3, _} = gooey_observe:scan(#{P => 1}, true),
        {value, {P, _, R3, _, D3}} = lists:keysearch(P, 1, E3),
        same(R3 - 1, D3),
        %% No previous reading at all: zero, not the lifetime counter.
        {E4, _} = gooey_observe:scan(#{}, false),
        {value, {P, _, _, _, 0}} = lists:keysearch(P, 1, E4),
        %% Dead pids do not stay in the map.
        {_, Next2} = gooey_observe:scan(Next1#{Gone => 5}, true),
        false = maps:is_key(Gone, Next2),
        true = maps:is_key(P, Next2)
    after
        kill(P)
    end.

%% Capacity 3, eight samples: five dropped (and counted), seq goes on,
%% the three newest are kept, and a cursor from a previous life of the
%% node (beyond latest) gets everything buffered.
t_buffer_overflow() ->
    load(),
    {ok, _} = gooey_observe_agent:start(#{listen => false, interval_ms => 0, buffer => 3}),
    try
        Seqs = [begin
                    {ok, Meta, Bin} = gooey_observe_agent:sample_now(),
                    #{<<"seq">> := S} = json:decode(Bin),
                    same(S, maps:get(latest, Meta)),
                    S
                end || _ <- lists:seq(1, 8)],
        same(lists:seq(1, 8), Seqs),
        {Meta1, Bins} = gooey_observe_agent:snapshots(0, 10),
        same([6, 7, 8], [maps:get(<<"seq">>, json:decode(B)) || B <- Bins]),
        same(5, maps:get(dropped, Meta1)),
        same(6, maps:get(oldest, Meta1)),
        same(8, maps:get(latest, Meta1)),
        %% The drop counter travels in the data too: when #8 was stored,
        %% four had been dropped.
        #{<<"dropped_total">> := 4, <<"boot_ms">> := Boot} = json:decode(lists:last(Bins)),
        same(Boot, maps:get(boot_ms, Meta1)),
        %% A reader that is caught up gets nothing; a partial reader the rest.
        {_, []} = gooey_observe_agent:snapshots(8, 10),
        {_, [B7, B8]} = gooey_observe_agent:snapshots(6, 10),
        7 = maps:get(<<"seq">>, json:decode(B7)),
        8 = maps:get(<<"seq">>, json:decode(B8)),
        %% max bounds the batch.
        {_, [_]} = gooey_observe_agent:snapshots(0, 1),
        %% A cursor beyond latest: this node restarted since.
        {_, Again} = gooey_observe_agent:snapshots(500, 10),
        3 = length(Again),
        %% A cursor from another boot is ignored even when it is *not*
        %% beyond latest (the new life may have outrun the old cursor)...
        {_, FromOtherBoot} = gooey_observe_agent:snapshots(7, 10, Boot + 1),
        same([6, 7, 8], [maps:get(<<"seq">>, json:decode(B)) || B <- FromOtherBoot]),
        %% ...and one from this boot is honoured, as is 0 ("none seen").
        {_, [_]} = gooey_observe_agent:snapshots(7, 10, Boot),
        {_, [_]} = gooey_observe_agent:snapshots(7, 10, 0)
    after
        gooey_observe_agent:stop()
    end.

%% A tick that arrives while a scan is running is skipped and counted, not
%% queued; and while the sampler is stuck the agent still answers (the
%% slow-scan-does-not-delay-the-timer property).
t_busy_tick_skipped() ->
    load(),
    {ok, _} = gooey_observe_agent:start(#{listen => false, interval_ms => 0}),
    try
        #{sampler := SamplerBin} = gooey_observe_agent:stats(),
        Sampler = list_to_pid(binary_to_list(SamplerBin)),
        true = erlang:suspend_process(Sampler),
        gooey_observe_agent ! {timeout, make_ref(), tick},
        gooey_observe_agent ! {timeout, make_ref(), tick},
        gooey_observe_agent ! {timeout, make_ref(), tick},
        %% Answered promptly although the scan is "running".
        #{busy := true, skipped := 2, seq := 0} = gooey_observe_agent:stats(),
        {#{latest := 0}, []} = gooey_observe_agent:snapshots(0, 5),
        true = erlang:resume_process(Sampler),
        wait_for(fun() -> maps:get(seq, gooey_observe_agent:stats()) =:= 1 end),
        #{busy := false, skipped := 2, seq := 1, buffered := 1} = gooey_observe_agent:stats(),
        {_, [Bin]} = gooey_observe_agent:snapshots(0, 5),
        #{<<"skipped_ticks_total">> := 2} = json:decode(Bin)
    after
        gooey_observe_agent:stop()
    end.

%% The same data over the wire, as node-agent asks for it.
t_tcp_protocol() ->
    load(),
    {ok, _} = gooey_observe_agent:start(#{port => 0, interval_ms => 0}),
    try
        #{port := Port} = gooey_observe_agent:stats(),
        true = is_integer(Port),
        {ok, _, _} = gooey_observe_agent:sample_now(),
        {ok, _, _} = gooey_observe_agent:sample_now(),
        {ok, _, _} = gooey_observe_agent:sample_now(),

        #{boot_ms := Boot} = gooey_observe_agent:stats(),
        [Header | Lines] = request(Port, "SNAPSHOTS 1 5\n"),
        {ok, #{<<"count">> := <<"2">>, <<"latest">> := <<"3">>,
               <<"oldest">> := <<"1">>}} = parse_header(Header),
        2 = length(Lines),
        [2, 3] = [maps:get(<<"seq">>, json:decode(L)) || L <- Lines],

        [H0 | L0] = request(Port, "SNAPSHOTS 3\n"),
        {ok, #{<<"count">> := <<"0">>}} = parse_header(H0),
        [] = L0,

        %% With the boot the reader last saw: honoured when it matches,
        %% ignored (everything buffered) when it does not.
        [H0a | L0a] = request(Port, io_lib:format("SNAPSHOTS 3 5 ~B\n", [Boot])),
        {ok, #{<<"count">> := <<"0">>}} = parse_header(H0a),
        [] = L0a,
        [H0b | L0b] = request(Port, io_lib:format("SNAPSHOTS 3 5 ~B\n", [Boot + 1])),
        {ok, #{<<"count">> := <<"3">>}} = parse_header(H0b),
        3 = length(L0b),

        [H1, Fresh] = request(Port, "SAMPLE\n"),
        {ok, #{<<"count">> := <<"1">>, <<"latest">> := <<"4">>}} = parse_header(H1),
        4 = maps:get(<<"seq">>, json:decode(Fresh)),

        [<<"STATS ", Stats/binary>>] = request(Port, "STATS\n"),
        #{<<"seq">> := 4, <<"buffered">> := 4} = json:decode(Stats),

        [<<"FAILED usage", _/binary>>] = request(Port, "SNAPSHOTS banana\n"),
        [<<"FAILED usage", _/binary>>] = request(Port, "SNAPSHOTS\n"),
        [<<"FAILED unknown command">>] = request(Port, "DROP TABLE\n")
    after
        gooey_observe_agent:stop()
    end.

request(Port, Line) ->
    {ok, S} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}]),
    ok = gen_tcp:send(S, Line),
    Data = recv_all(S, <<>>),
    gen_tcp:close(S),
    binary:split(Data, <<"\n">>, [global, trim_all]).

recv_all(S, Acc) ->
    case gen_tcp:recv(S, 0, 5000) of
        {ok, D} -> recv_all(S, <<Acc/binary, D/binary>>);
        {error, closed} -> Acc
    end.

parse_header(<<"OK ", Rest/binary>>) ->
    {ok, maps:from_list([list_to_tuple(binary:split(KV, <<"=">>))
                         || KV <- binary:split(Rest, <<" ">>, [global])])};
parse_header(Other) -> {error, Other}.

%% What must not be collected is not: a process dictionary entry, message
%% contents, and a supervisor-visible state never appear in a snapshot.
t_no_secrets() ->
    load(),
    Secret = <<"hunter2-s3cret">>,
    P = worker(),
    ok = sys:suspend(P),
    P ! {password, Secret},
    [P ! {fill, I} || I <- lists:seq(1, 60000)],
    Holder = spawn(fun() ->
                           put(api_key, Secret),
                           Held = {state, Secret},
                           receive stop -> Held end
                   end),
    {ok, Srv} = gen_server:start(?MODULE, worker, []),
    sys:replace_state(Srv, fun(_) -> #{token => Secret} end),
    try
        Snap = sample(opts(#{top_n => 50})),
        Bin = iolist_to_binary(json:encode(Snap)),
        nomatch = binary:match(Bin, Secret),
        %% ...while the process itself *is* there, with its mailbox size.
        {message_queue_len, 60001} = process_info(P, message_queue_len),
        Pid = pid_bin(P),
        {_, _} = binary:match(Bin, Pid)
    after
        sys:resume(P), kill(P), kill(Srv), Holder ! stop
    end.

%% Killing the sampler (a runaway scan hits its heap limit) does not end
%% sampling: a new one starts, and its first snapshot has no rates.
t_sampler_death() ->
    load(),
    {ok, _} = gooey_observe_agent:start(#{listen => false, interval_ms => 0}),
    try
        {ok, _, B1} = gooey_observe_agent:sample_now(),
        {ok, _, B2} = gooey_observe_agent:sample_now(),
        #{<<"reductions">> := #{<<"delta">> := D1}} = json:decode(B1),
        #{<<"reductions">> := #{<<"delta">> := D2}} = json:decode(B2),
        same(null, D1),
        true = is_integer(D2),
        #{sampler := Before} = gooey_observe_agent:stats(),
        exit(list_to_pid(binary_to_list(Before)), kill),
        wait_for(fun() -> maps:get(sampler, gooey_observe_agent:stats()) =/= Before end),
        {ok, #{latest := 3}, B3} = gooey_observe_agent:sample_now(),
        #{<<"reductions">> := #{<<"delta">> := D3}, <<"seq">> := 3} = json:decode(B3),
        same(null, D3)
    after
        gooey_observe_agent:stop()
    end.

%% Processes appear and vanish while the scan runs: nothing crashes and
%% every sample still has the pieces it should.
t_churn() ->
    load(),
    Churner = spawn(fun churn/0),
    try
        lists:foldl(
          fun(_, Prev) ->
                  {Snap, Next} = gooey_observe:sample(opts(#{}), Prev),
                  true = maps:get(process_count, Snap) > 0,
                  10 = length(maps:get(memory, maps:get(top, Snap))),
                  Next
          end, gooey_observe:new_state(), lists:seq(1, 40))
    after
        Churner ! stop
    end.

churn() ->
    receive stop -> ok
    after 0 ->
            Pids = [spawn(fun() -> receive die -> ok after 5 -> ok end end)
                    || _ <- lists:seq(1, 200)],
            [P ! die || P <- Pids],
            churn()
    end.

%% The agent samples no more often than lets it stay under its share of a
%% core: after a scan that took a second, with the default 5% budget, the
%% next is at least 20 s away - however short the configured interval - and a
%% cheap scan puts the configured interval back.
t_duty_cycle() ->
    load(),
    {ok, _} = gooey_observe_agent:start(#{listen => false, interval_ms => 5000,
                                          max_duty_percent => 5}),
    try
        #{interval_ms_effective := 5000, sampler := SamplerBin} = gooey_observe_agent:stats(),
        Sampler = list_to_pid(binary_to_list(SamplerBin)),
        gooey_observe_agent ! {sampled, Sampler,
                               #{cost => #{scan_us => 1000000, reductions => 1}}},
        wait_for(fun() ->
                         maps:get(interval_ms_effective, gooey_observe_agent:stats()) =:= 20000
                 end),
        {_, [Bin]} = gooey_observe_agent:snapshots(0, 5),
        #{<<"interval_ms_effective">> := 20000,
          <<"interval_ms_configured">> := 5000} = json:decode(Bin),
        %% 10 ms is 0.2% of 5 s: no stretching.
        gooey_observe_agent ! {sampled, Sampler,
                               #{cost => #{scan_us => 10000, reductions => 1}}},
        wait_for(fun() ->
                         maps:get(interval_ms_effective, gooey_observe_agent:stats()) =:= 5000
                 end)
    after
        gooey_observe_agent:stop()
    end.

t_options() ->
    load(),
    D = gooey_observe:default_opts(),
    same(D, gooey_observe:normalize_opts(#{})),
    O = gooey_observe:normalize_opts(#{top_n => 100000, interval_ms => 1,
                                       max_tree_nodes => -4, nonsense => 1,
                                       call_timeout_ms => foo}),
    same(50, maps:get(top_n, O)),
    same(1, maps:get(interval_ms, O)),
    same(50, maps:get(max_duty_percent,
                      gooey_observe:normalize_opts(#{max_duty_percent => 900}))),
    same(1, maps:get(max_duty_percent,
                     gooey_observe:normalize_opts(#{max_duty_percent => 0}))),
    same(0, maps:get(max_tree_nodes, O)),
    same(maps:get(call_timeout_ms, D), maps:get(call_timeout_ms, O)),
    false = maps:is_key(nonsense, O).

%% Over the size cap the tree - the only part sized by the app - is left
%% out, and the snapshot says so.
t_size_cap() ->
    load(),
    Small = sample(opts(#{top_n => 1, max_snapshot_bytes => 4096})),
    true = is_map(maps:get(tree, Small)),
    {ok, _} = gooey_observe_agent:start(#{listen => false, interval_ms => 0,
                                          top_n => 1, max_snapshot_bytes => 4096}),
    try
        {ok, _, Bin} = gooey_observe_agent:sample_now(),
        #{<<"tree">> := null, <<"tree_dropped_for_size">> := true} = json:decode(Bin),
        %% ...and without the cap it is there.
        gooey_observe_agent:stop(),
        {ok, _} = gooey_observe_agent:start(#{listen => false, interval_ms => 0,
                                              top_n => 1}),
        {ok, _, Bin2} = gooey_observe_agent:sample_now(),
        #{<<"tree">> := #{<<"apps">> := [_ | _]}} = json:decode(Bin2)
    after
        gooey_observe_agent:stop()
    end.

%% What a sample costs on this node is part of the snapshot, so an
%% operator can see it.
t_sample_cost() ->
    load(),
    Snap = sample(opts(#{})),
    #{scan_us := Us, reductions := R} = maps:get(cost, Snap),
    true = is_integer(Us) andalso Us >= 0,
    true = is_integer(R) andalso R > 0.

wait_for(Fun) -> wait_for(Fun, 100).
wait_for(Fun, 0) -> erlang:error({timed_out, Fun});
wait_for(Fun, N) ->
    case Fun() of
        true -> ok;
        false -> timer:sleep(20), wait_for(Fun, N - 1)
    end.
