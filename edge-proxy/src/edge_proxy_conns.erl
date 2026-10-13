%% Long-lived connections (upgraded: WebSockets and the like) per target,
%% and what happens to them when their target is drained.
%%
%% A request is over in moments; an upgraded connection can last days, so
%% it is the only thing that can keep an old instance busy after a deploy
%% moved on. Each one registers here (the process is monitored, so a
%% connection that dies leaves no trace), which gives the table:
%%
%%   - the count the metrics report (`gooey_edge_websockets_active`), and
%%   - the drain: when a target starts draining it gets no new connections;
%%     once its open ones have all closed it is dropped from the routing
%%     table, and if some are still open after the drain timeout they are
%%     told `going_away` (closed with WebSocket code 1001, so clients
%%     reconnect - to a ready target) and, a few seconds later, cut.
%%
%% Plain requests aren't tracked: they finish on their own, and the
%% target's idle pooled connections are closed when it is dropped.
-module(edge_proxy_conns).
-behaviour(gen_server).

-export([start_link/0, register/3, count/1, target_draining/2, target_removed/2,
         target_undrained/1, going_away_all/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-define(TABLE, edge_proxy_conns_by_target).
%% After `going_away`, how long a connection has to close properly.
-define(GRACE_MS, 3000).

-record(state, {
    monitors = #{} :: #{reference() => {pid(), binary(), tuple()}},
    %% TargetId -> #{key, target, deadline, signalled_at}
    draining = #{} :: map()
}).

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% The connection process `Pid` is about to carry an upgraded connection to
%% `TargetId`. A call, made before the client is told the upgrade happened:
%% a drain check can never see a target as idle while one of its
%% connections is still being set up.
register(Pid, Key, TargetId) -> gen_server:call(?MODULE, {register, Pid, Key, TargetId}).

count(TargetId) -> length(ets:lookup(?TABLE, TargetId)).

%% The routing table moved `Target` to draining.
target_draining(Key, Target) -> gen_server:cast(?MODULE, {draining, Key, Target}).

%% `Target` is serving again (a node that was draining is healthy): its drain
%% is called off.
target_undrained(TargetId) -> gen_server:cast(?MODULE, {undrained, TargetId}).

%% Tell every upgraded connection on a target to go away (close, 1001)
%% without forgetting the target: it is unhealthy, not gone.
going_away_all(TargetId) ->
    [Pid ! going_away || {_, Pid} <- ets:lookup(?TABLE, TargetId)],
    ok.

%% The control plane no longer lists `Target` (its instance stopped).
target_removed(Key, Target) -> gen_server:cast(?MODULE, {removed, Key, Target}).

init([]) ->
    ets:new(?TABLE, [named_table, public, bag, {read_concurrency, true}]),
    schedule(),
    {ok, #state{}}.

handle_call({register, Pid, {AppId, _} = Key, TargetId}, _From, #state{monitors = M} = S) ->
    Ref = erlang:monitor(process, Pid),
    ets:insert(?TABLE, {TargetId, Pid}),
    edge_proxy_metrics:gauge({ws_active, AppId, TargetId}, 1),
    edge_proxy_metrics:inc({ws_total, AppId, TargetId}),
    {reply, ok, S#state{monitors = M#{Ref => {Pid, TargetId, Key}}}};
handle_call(_, _, S) -> {reply, ok, S}.

handle_cast({draining, Key, #{id := Id} = Target}, #state{draining = D} = S) ->
    Timeout = edge_proxy_config:get(drain_timeout_ms),
    case maps:is_key(Id, D) of
        true -> {noreply, S};
        false ->
            Entry = #{key => Key, target => Target, deadline => now_ms() + Timeout},
            {noreply, S#state{draining = D#{Id => Entry}}}
    end;
handle_cast({undrained, Id}, #state{draining = D} = S) ->
    {noreply, S#state{draining = maps:remove(Id, D)}};
handle_cast({removed, Key, #{id := Id} = Target}, S) ->
    %% Gone from the control plane: nothing is left to serve them.
    going_away(Id),
    forget(Key, Target),
    {noreply, S#state{draining = maps:remove(Id, S#state.draining)}}.

handle_info({'DOWN', Ref, process, Pid, _}, #state{monitors = M} = S) ->
    case maps:take(Ref, M) of
        {{Pid, TargetId, {AppId, _}}, M1} ->
            ets:delete_object(?TABLE, {TargetId, Pid}),
            edge_proxy_metrics:gauge({ws_active, AppId, TargetId}, -1),
            {noreply, S#state{monitors = M1}};
        error -> {noreply, S}
    end;
handle_info(tick, #state{draining = D} = S) ->
    schedule(),
    Now = now_ms(),
    D1 = maps:fold(fun(Id, Entry, Acc) ->
        case step(Id, Entry, Now) of
            done -> Acc;
            {keep, Entry1} -> Acc#{Id => Entry1}
        end
    end, #{}, D),
    {noreply, S#state{draining = D1}};
handle_info(_, S) -> {noreply, S}.

%% One look at a draining target: `done` once nothing of it is open (it is
%% dropped from the table); otherwise what to keep, having acted if its
%% time has come - the drain timeout tells its connections `going_away`,
%% and the grace after that cuts whatever is left.
step(Id, #{key := Key, target := Target} = Entry, Now) ->
    case count(Id) of
        0 -> forget(Key, Target), done;
        _ ->
            case Entry of
                #{cut := true} -> {keep, Entry};
                #{signalled_at := At} when Now - At >= ?GRACE_MS ->
                    edge_proxy_metrics:inc({ws_closed, drain_cut}),
                    [exit(Pid, kill) || {_, Pid} <- ets:lookup(?TABLE, Id)],
                    {keep, Entry#{cut => true}};
                #{signalled_at := _} -> {keep, Entry};
                #{deadline := Deadline} when Now >= Deadline ->
                    going_away(Id),
                    {keep, Entry#{signalled_at => Now}};
                _ -> {keep, Entry}
            end
    end.

going_away(TargetId) ->
    [Pid ! going_away || {_, Pid} <- ets:lookup(?TABLE, TargetId)],
    ok.

%% The edge is done with a target: out of the table, no idle connections.
forget(Key, #{id := Id, host := Host, port := Port}) ->
    edge_proxy_table:drop_target(Key, Id),
    edge_proxy_pool:purge(Host, Port),
    ok.

schedule() ->
    erlang:send_after(edge_proxy_config:get(drain_check_ms), self(), tick).

now_ms() -> erlang:monotonic_time(millisecond).
