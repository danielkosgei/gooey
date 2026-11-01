%% The scheduling, buffering and wire half of the guest observe agent
%% (the data itself is `gooey_observe`). Runs *inside* the tenant
%% release's node, started next to `gooey_upgrade_agent` by the same
%% patched `-eval` line (see `hot_upgrade.gleam`'s `stage_guest_agent`),
%% and answers node-agent over the same guest link. The design, the
%% snapshot schema and the overhead numbers are in
%% docs/node-observability.md; in short:
%%
%%   * a ticker re-arms itself every `interval_ms` and asks a *sampler
%%     process* for a snapshot; the sampler does the O(processes) scan
%%     at low priority, so a slow scan delays neither the ticker nor the
%%     answers to node-agent. A tick that arrives while the previous scan
%%     is still running is skipped (and counted), never queued.
%%   * snapshots land in a small bounded buffer, numbered by a
%%     monotonically increasing `seq` and stamped with the node's boot
%%     time, so the reader can tell a gap (buffer overflow) from a
%%     restart (different `boot_ms`). On overflow the oldest snapshot is
%%     dropped and `dropped` is incremented - and reported.
%%   * the reader pulls. node-agent can reach the guest but the guest has
%%     no route to the control plane, so "streaming" is a cursor:
%%     `SNAPSHOTS <since_seq>` returns everything newer, once. Nothing is
%%     ever sent unasked, so a slow or absent reader costs the node
%%     nothing beyond the buffer.
%%
%% Wire protocol (line-based, like `gooey_upgrade_agent`; JSON bodies,
%% each on one line):
%%
%%   SNAPSHOTS <since_seq> [<max> [<boot_ms>]]\n
%%     OK count=<n> latest=<seq> oldest=<seq> boot=<ms> dropped=<n> skipped=<n>\n
%%     <n lines: one JSON snapshot each, oldest first>
%%     Snapshots with seq > since_seq, at most <max> (default 5). A reader
%%     whose cursor is from a previous life of this node must not skip the
%%     new life's first snapshots: if <boot_ms> is given and is not this
%%     node's boot time, or since_seq is *beyond* latest, the cursor is
%%     ignored and everything buffered is returned.
%%   SAMPLE\n
%%     The same shape, with exactly one line: a fresh snapshot taken
%%     now (also stored in the buffer). For on-demand checks.
%%   STATS\n
%%     STATS <json>\n   counters only, no scan.
%%
%% A request that is not understood gets `FAILED <reason>\n`.
-module(gooey_observe_agent).

-behaviour(gen_server).

-export([start/0, start/1, stop/0, port/0, snapshots/2, snapshots/3,
         sample_now/0, stats/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-define(DEFAULT_PORT, 4500).
-define(DEFAULT_BUFFER, 12).
-define(SEND_TIMEOUT_MS, 5000).
-define(USAGE, <<"FAILED usage: SNAPSHOTS <since_seq> [<max> [<boot_ms>]]\n">>).

-record(st, {opts,
             capacity,
             boot_ms,
             seq = 0,
             buffer = queue:new(),   % {Seq, Bin} oldest first
             dropped = 0,
             skipped = 0,
             sampler,                % pid | undefined
             sampler_mon,
             busy = false,           % a scan is in flight
             waiting = [],           % SAMPLE callers whose scan is in flight
             pending = [],           % SAMPLE callers that need the *next* scan
             timer,
             min_interval_ms = 0,    % the duty-cycle floor, from the last scan
             listener,
             last_cost = null}).

%% ------------------------------------------------------------------ api

port() ->
    case os:getenv("GOOEY_OBSERVE_PORT") of
        false -> ?DEFAULT_PORT;
        P -> list_to_integer(P)
    end.

%% Called once at boot from the patched `-eval` line. Unsupervised and
%% unlinked on purpose, like `gooey_upgrade_agent`: if observation breaks
%% it must not take the tenant's release down with it. Never raises.
start() ->
    try start(env_opts())
    catch Class:Reason -> {error, {Class, Reason}}
    end.

%% `Opts` may carry the `gooey_observe` options plus `port` (0 = pick
%% one), `buffer` (snapshots kept) and `listen` (false = no TCP, for
%% tests).
start(Opts) ->
    gen_server:start({local, ?MODULE}, ?MODULE, Opts, []).

stop() ->
    gen_server:stop(?MODULE).

%% Snapshots newer than `Since`, at most `Max`.
%% -> {Meta :: map(), [binary()]}
snapshots(Since, Max) ->
    snapshots(Since, Max, 0).

%% `Boot` is the boot time the reader last saw (0 = it has not seen one).
snapshots(Since, Max, Boot) ->
    gen_server:call(?MODULE, {snapshots, Since, Max, Boot}, 10000).

%% A fresh snapshot, taken now. -> {ok, Meta, Bin} | {error, Reason}
sample_now() ->
    gen_server:call(?MODULE, sample_now, 30000).

stats() ->
    gen_server:call(?MODULE, stats, 5000).

env_opts() ->
    Getters = [{"GOOEY_OBSERVE_INTERVAL_MS", interval_ms},
               {"GOOEY_OBSERVE_TOP_N", top_n},
               {"GOOEY_OBSERVE_BUFFER", buffer},
               {"GOOEY_OBSERVE_CALL_TIMEOUT_MS", call_timeout_ms},
               {"GOOEY_OBSERVE_MAX_TREE_NODES", max_tree_nodes}],
    maps:from_list(
      lists:filtermap(
        fun({Var, Key}) ->
                case os:getenv(Var) of
                    false -> false;
                    V -> try {true, {Key, list_to_integer(V)}}
                         catch _:_ -> false end
                end
        end, Getters)).

%% -------------------------------------------------------------- server

init(Given) ->
    process_flag(trap_exit, true),
    Opts = gooey_observe:normalize_opts(Given),
    Capacity = case maps:get(buffer, Given, ?DEFAULT_BUFFER) of
                   B when is_integer(B), B >= 1, B =< 1000 -> B;
                   _ -> ?DEFAULT_BUFFER
               end,
    St0 = #st{opts = Opts,
              capacity = Capacity,
              boot_ms = boot_ms()},
    St1 = start_sampler(St0),
    Listener = case maps:get(listen, Given, true) of
                   true -> start_listener(maps:get(port, Given, port()));
                   false -> undefined
               end,
    {ok, arm(St1#st{listener = Listener})}.

%% When this node started, in unix ms. Stable for the node's life, and
%% different after a restart: the reader's restart detector.
boot_ms() ->
    erlang:system_time(millisecond) - element(1, erlang:statistics(wall_clock)).

arm(St = #st{opts = Opts}) ->
    case maps:get(interval_ms, Opts) of
        0 -> St;
        Ms ->
            St#st{timer = erlang:start_timer(max(Ms, St#st.min_interval_ms),
                                             self(), tick)}
    end.

%% The duty-cycle governor: a scan that took `ScanUs` microseconds may use at
%% most `max_duty_percent` of the time, so the next tick is at least
%% ScanUs / (percent / 100) away. A node with a few thousand processes is
%% sampled at the configured interval; one with hundreds of thousands, whose
%% scan takes a second or more, is sampled less often rather than made to
%% spend a large share of a core watching itself.
duty_floor_ms(ScanUs, DutyPercent) when is_integer(ScanUs), ScanUs > 0 ->
    (ScanUs * 100 + DutyPercent * 1000 - 1) div (DutyPercent * 1000);
duty_floor_ms(_, _) ->
    0.

handle_call({snapshots, Since, Max, Boot}, _From, St) ->
    {reply, select(Since, Max, Boot, St), St};
handle_call(sample_now, From, St = #st{busy = true, pending = P}) ->
    %% A scan is already running, but it started before this call: the
    %% caller wants a snapshot of *now*, so it waits for the next one.
    {noreply, St#st{pending = [From | P]}};
handle_call(sample_now, From, St) ->
    {noreply, request_sample(St#st{waiting = [From]})};
handle_call(stats, _From, St) ->
    {reply, stats_map(St), St};
handle_call(_Other, _From, St) ->
    {reply, {error, unknown_call}, St}.

handle_cast(_Msg, St) -> {noreply, St}.

handle_info({timeout, _Ref, tick}, St) ->
    St1 = case St#st.busy of
              true -> St#st{skipped = St#st.skipped + 1};
              false -> request_sample(St)
          end,
    {noreply, arm(St1)};
handle_info({sampled, Pid, Snapshot}, St = #st{sampler = Pid}) ->
    {noreply, next_pending(store(Snapshot, St#st{busy = false}))};
handle_info({sample_failed, Pid, Reason}, St = #st{sampler = Pid}) ->
    error_logger:error_msg("gooey_observe_agent: sample failed: ~p~n", [Reason]),
    {noreply, next_pending(answer_waiting({error, Reason}, St#st{busy = false}))};
handle_info({'DOWN', Mon, process, _Pid, Reason}, St = #st{sampler_mon = Mon}) ->
    %% The sampler died (e.g. hit its heap limit). Start a fresh one; the
    %% next snapshot has no reduction rates, since its memory of the last
    %% scan went with it.
    error_logger:error_msg("gooey_observe_agent: sampler exited: ~p~n", [Reason]),
    St1 = answer_waiting({error, {sampler_exited, Reason}}, St),
    {noreply, next_pending(start_sampler(St1#st{busy = false}))};
handle_info(_Other, St) ->
    {noreply, St}.

terminate(_Reason, #st{listener = L}) ->
    case L of
        undefined -> ok;
        {Pid, Socket} -> _ = gen_tcp:close(Socket), exit(Pid, kill), ok
    end,
    ok.

%% ------------------------------------------------------------- sampler

start_sampler(St = #st{opts = Opts}) ->
    Server = self(),
    {Pid, Mon} = spawn_opt(
                   fun() -> sampler_loop(Server, Opts, gooey_observe:new_state()) end,
                   [monitor, {priority, low}]),
    St#st{sampler = Pid, sampler_mon = Mon, busy = false}.

request_sample(St = #st{sampler = Pid}) ->
    Pid ! sample,
    St#st{busy = true}.

%% Callers that arrived mid-scan get a scan of their own now.
next_pending(St = #st{pending = []}) -> St;
next_pending(St = #st{pending = P, waiting = W}) ->
    request_sample(St#st{pending = [], waiting = W ++ P}).

sampler_loop(Server, Opts, Prev) ->
    receive
        sample ->
            %% A runaway scan is killed, not allowed to grow without bound
            %% inside the tenant's node. What a scan needs grows with the
            %% number of processes (the list of them, and the map of their
            %% reductions kept for the next scan, twice over for the copy a
            %% garbage collection makes: measured at about 30 words each), so
            %% the limit does too, with headroom: it is a backstop, not a
            %% budget.
            process_flag(max_heap_size,
                         #{size => 1000000 + 100 * erlang:system_info(process_count),
                           kill => true, error_logger => true}),
            try gooey_observe:sample(Opts, Prev) of
                {Snapshot, Prev1} ->
                    Server ! {sampled, self(), Snapshot},
                    sampler_loop(Server, Opts, Prev1)
            catch Class:Reason ->
                    Server ! {sample_failed, self(), {Class, Reason}},
                    sampler_loop(Server, Opts, Prev)
            end
    end.

%% ------------------------------------------------------------- buffer

store(Snapshot, St = #st{seq = Seq0, opts = Opts, boot_ms = Boot,
                         buffer = Q, capacity = Cap, dropped = Dropped0,
                         skipped = Skipped}) ->
    Seq = Seq0 + 1,
    Stamped = Snapshot#{seq => Seq,
                        boot_ms => Boot,
                        interval_ms_configured => maps:get(interval_ms, Opts),
                        interval_ms_effective =>
                            max(maps:get(interval_ms, Opts),
                                duty_floor_ms(
                                  case maps:get(cost, Snapshot, null) of
                                      #{scan_us := U0} -> U0;
                                      _ -> 0
                                  end,
                                  maps:get(max_duty_percent, Opts))),
                        dropped_total => Dropped0,
                        skipped_ticks_total => Skipped},
    Bin = encode(Stamped, maps:get(max_snapshot_bytes, Opts)),
    {Q1, Dropped} = push(Cap, {Seq, Bin}, Q, Dropped0),
    Cost = maps:get(cost, Snapshot, null),
    ScanUs = case Cost of #{scan_us := U} -> U; _ -> 0 end,
    Floor = duty_floor_ms(ScanUs, maps:get(max_duty_percent, Opts)),
    St1 = St#st{seq = Seq, buffer = Q1, dropped = Dropped, last_cost = Cost,
                min_interval_ms = Floor},
    answer_waiting({ok, Seq, Bin}, St1).

push(Cap, Item, Q, Dropped) ->
    Q1 = queue:in(Item, Q),
    case queue:len(Q1) > Cap of
        true -> {_, Q2} = queue:out(Q1), {Q2, Dropped + 1};
        false -> {Q1, Dropped}
    end.

%% JSON, on one line. Over the size cap the tree - the only part whose
%% size depends on the app - is dropped, and the snapshot says so.
encode(Snapshot, MaxBytes) ->
    Bin = iolist_to_binary(json:encode(Snapshot)),
    case byte_size(Bin) > MaxBytes of
        false -> Bin;
        true ->
            Slim = Snapshot#{tree => null, tree_dropped_for_size => true},
            iolist_to_binary(json:encode(Slim))
    end.

answer_waiting(Result, St = #st{waiting = Waiting, boot_ms = Boot}) ->
    lists:foreach(
      fun(From) ->
              Reply = case Result of
                          {ok, Seq, Bin} -> {ok, meta(St#st{seq = Seq}, Boot), Bin};
                          {error, _} = E -> E
                      end,
              gen_server:reply(From, Reply)
      end, Waiting),
    St#st{waiting = []}.

meta(St = #st{buffer = Q}, Boot) ->
    {Oldest, Latest} = case queue:is_empty(Q) of
                           true -> {0, 0};
                           false -> {element(1, queue:get(Q)),
                                     element(1, queue:get_r(Q))}
                       end,
    #{latest => max(Latest, St#st.seq),
      oldest => Oldest,
      boot_ms => Boot,
      dropped => St#st.dropped,
      skipped => St#st.skipped}.

select(Since, Max, SeenBoot, St = #st{buffer = Q, boot_ms = Boot}) ->
    All = queue:to_list(Q),
    Latest = case All of [] -> 0; _ -> element(1, lists:last(All)) end,
    %% A cursor from before a restart - the reader saw another boot, or it
    %% is beyond anything we have - is not a cursor into this life.
    Stale = (SeenBoot =/= 0 andalso SeenBoot =/= Boot) orelse Since > Latest,
    Effective = case Stale of true -> 0; false -> Since end,
    Newer = [Bin || {Seq, Bin} <- All, Seq > Effective],
    Picked = lists:sublist(Newer, max(1, Max)),
    {meta(St, Boot), Picked}.

stats_map(St = #st{opts = Opts, last_cost = Cost}) ->
    (meta(St, St#st.boot_ms))#{interval_ms => maps:get(interval_ms, Opts),
                               interval_ms_effective =>
                                   max(maps:get(interval_ms, Opts),
                                       St#st.min_interval_ms),
                               top_n => maps:get(top_n, Opts),
                               capacity => St#st.capacity,
                               buffered => queue:len(St#st.buffer),
                               seq => St#st.seq,
                               busy => St#st.busy,
                               sampler => gooey_observe:fmt(St#st.sampler),
                               port => listen_port(St#st.listener),
                               last_cost => Cost}.

listen_port(undefined) -> null;
listen_port({_Pid, Socket}) ->
    case inet:port(Socket) of
        {ok, P} -> P;
        _ -> null
    end.

%% ----------------------------------------------------------------- tcp

start_listener(Port) ->
    case gen_tcp:listen(Port, [binary, {packet, line}, {active, false},
                               {reuseaddr, true}, {send_timeout, ?SEND_TIMEOUT_MS},
                               {send_timeout_close, true}]) of
        {ok, Socket} ->
            %% Linked, so the listener does not outlive the server (and
            %% keep the port) if the server ever crashes.
            Pid = spawn_link(fun() -> accept_loop(Socket) end),
            gen_tcp:controlling_process(Socket, Pid),
            {Pid, Socket};
        {error, Reason} ->
            error_logger:error_msg("gooey_observe_agent: listen failed: ~p~n",
                                   [Reason]),
            undefined
    end.

accept_loop(Socket) ->
    case gen_tcp:accept(Socket) of
        {ok, Conn} ->
            Pid = spawn(fun() -> receive go -> serve(Conn) end end),
            gen_tcp:controlling_process(Conn, Pid),
            Pid ! go,
            accept_loop(Socket);
        {error, closed} -> ok;
        {error, _} -> accept_loop(Socket)
    end.

serve(Conn) ->
    case gen_tcp:recv(Conn, 0, 5000) of
        {ok, Line} ->
            Reply = try handle_line(string:trim(binary_to_list(Line)))
                    catch _:R -> [<<"FAILED ">>, flat(R), <<"\n">>]
                    end,
            gen_tcp:send(Conn, Reply);
        {error, _} -> ok
    end,
    gen_tcp:close(Conn).

handle_line("SNAPSHOTS " ++ Args) ->
    case lists:map(fun to_int/1, string:tokens(Args, " ")) of
        [Since] when is_integer(Since), Since >= 0 ->
            reply_snapshots(Since, 5, 0);
        [Since, Max] when is_integer(Since), is_integer(Max),
                          Since >= 0, Max >= 1 ->
            reply_snapshots(Since, Max, 0);
        [Since, Max, Boot] when is_integer(Since), is_integer(Max),
                                is_integer(Boot), Since >= 0, Max >= 1,
                                Boot >= 0 ->
            reply_snapshots(Since, Max, Boot);
        _ -> ?USAGE
    end;
handle_line("SNAPSHOTS") ->
    ?USAGE;
handle_line("SAMPLE") ->
    case sample_now() of
        {ok, Meta, Bin} -> [header(1, Meta), Bin, <<"\n">>];
        {error, Reason} -> [<<"FAILED ">>, flat(Reason), <<"\n">>]
    end;
handle_line("STATS") ->
    [<<"STATS ">>, json:encode(stats()), <<"\n">>];
handle_line(_) ->
    <<"FAILED unknown command\n">>.

to_int(Token) ->
    try list_to_integer(Token)
    catch _:_ -> error
    end.

reply_snapshots(Since, Max, Boot) ->
    {Meta, Bins} = snapshots(Since, Max, Boot),
    [header(length(Bins), Meta) | [[B, <<"\n">>] || B <- Bins]].

header(Count, #{latest := Latest, oldest := Oldest, boot_ms := Boot,
                dropped := Dropped, skipped := Skipped}) ->
    io_lib:format("OK count=~B latest=~B oldest=~B boot=~B dropped=~B skipped=~B~n",
                  [Count, Latest, Oldest, Boot, Dropped, Skipped]).

flat(Term) ->
    binary:replace(gooey_observe:fmt(Term), <<"\n">>, <<" ">>, [global]).
