%% What the edge itself knows about its targets' health (docs/edge-failover.md).
%%
%% The control plane says which targets are `ready`, `draining` or
%% `unhealthy` - but it hears of a node's death in seconds, and the edge
%% finds out with the next request. So the edge keeps its own view too, from
%% what happens on the wire, and a target takes traffic only if *both* agree
%% (when they disagree the edge is the more cautious: the control plane's
%% "healthy" never overrides what the edge has just seen fail; its "unhealthy"
%% always wins, even over a target the edge can still reach).
%%
%% **The breaker** (per target). `report_fail/1` counts consecutive transport
%% failures - connection refused, reset, closed before an answer, no answer
%% in time. At `breaker_failures` the target is *open*: no new requests, its
%% in-flight requests are aborted (so they fail over now, not at a timeout),
%% its idle pooled connections are closed. After a cooldown it is probed
%% with plain TCP connects - never with user requests, so a node that is
%% still dead costs no one a failed request - and `breaker_successes` in a
%% row let it back (slow-started, see `rejoined_at/1`). A failed probe doubles
%% the cooldown up to a maximum, so a flapping node is tried ever more rarely.
%% One success while merely *failing* (not yet open) clears the count.
%%
%% **In-flight requests** register the socket they wait on (`inflight_start/2`)
%% so that `abort/1` can close it from outside: the request process, blocked
%% reading, sees `closed` at once and the router retries or answers.
%%
%% **The retry budget** limits how much extra load failover may add:
%% `allow_retry/0` grants a retry only while retries are under a percentage
%% of the last 10 seconds' requests (with a floor, for quiet apps).
%%
%% Readers use ETS only - `routable/1`, `rejoined_at/1`, `note_request/0`
%% and `report_ok/1` never send a message unless something is wrong; one
%% process (this one) owns every write to the breaker table.
-module(edge_proxy_health).
-behaviour(gen_server).

-export([start_link/0, take_aborted/1, routable/1, report_ok/1, report_fail/1, eject/1, rejoin/1,
         rejoined_at/1, forget/1, inflight_start/2, inflight_end/2, abort/1,
         note_request/0, allow_retry/0, open_targets/0, state/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-define(BREAKERS, edge_proxy_breakers).
-define(INFLIGHT, edge_proxy_inflight).
-define(WINDOW, edge_proxy_retry_window).
-define(REJOINED, edge_proxy_rejoined).
-define(HISTORY, edge_proxy_breaker_history).
-define(EJECTED, edge_proxy_ejected).
-define(ABORTED, edge_proxy_aborted).
-define(SWEEP_MS, 5000).
-define(WINDOW_SECONDS, 10).

%% Breaker rows: `{Id, failing, Count}` or `{Id, open, Cooldown, Successes}`.
%% No row: closed, nothing counted.
-record(state, {open = #{} :: #{binary() => map()}}).

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

init([]) ->
    Opts = [named_table, public, set, {read_concurrency, true}, {write_concurrency, true}],
    ets:new(?BREAKERS, Opts),
    ets:new(?REJOINED, Opts),
    %% `{Id, Cooldown, ClosedAt}`: how long the cooldown was when a target was
    %% last let back in - so that one that fails again soon is out for longer.
    ets:new(?HISTORY, Opts),
    %% Targets the control plane has reported unhealthy.
    ets:new(?EJECTED, Opts),
    %% Sockets closed on purpose by `abort/1`: `{Socket, At}`.
    ets:new(?ABORTED, Opts),
    ets:new(?WINDOW, [named_table, public, set, {write_concurrency, true}]),
    ets:new(?INFLIGHT, [named_table, public, bag, {write_concurrency, true}]),
    erlang:send_after(?SWEEP_MS, self(), sweep),
    {ok, #state{}}.

handle_call(_, _, S) -> {reply, ok, S}.

%% ------------------------------------------------------- the request path

%% May this target take a new request, as far as the edge's own view goes?
routable(Id) ->
    try
        case ets:lookup(?BREAKERS, Id) of
            [{_, open, _, _}] -> false;
            _ -> not ets:member(?EJECTED, Id)
        end
    catch error:badarg -> true        % not running: nothing known against it
    end.

state(Id) ->
    case ets:lookup(?BREAKERS, Id) of
        [{_, open, _, _}] -> open;
        [{_, failing, N}] -> {failing, N};
        [] -> closed
    end.

open_targets() ->
    [Id || {Id, open, _, _} <- ets:tab2list(?BREAKERS)].

%% A response was received from the target. Costs one lookup; a message only
%% if there is a failure count to clear.
report_ok(Id) ->
    case ets:lookup(?BREAKERS, Id) of
        [{_, failing, _}] -> gen_server:cast(?MODULE, {ok, Id});
        _ -> ok
    end.

%% The target failed at the transport level (`Target`: its map).
report_fail(Target) ->
    gen_server:cast(?MODULE, {fail, Target}).

%% The control plane said this target is unhealthy: it is not routable (not
%% even to retry on), what is in flight on it is stopped, and its idle
%% connections are closed. (Marked at once, by the caller - not after the
%% message is handled - so no request can slip in between.)
eject(#{id := Id} = Target) ->
    ets:insert(?EJECTED, {Id}),
    gen_server:cast(?MODULE, {eject, Target}).

%% The control plane says it is healthy again: take traffic slowly at first.
rejoin(Id) ->
    ets:delete(?EJECTED, Id),
    ets:insert(?REJOINED, {Id, erlang:monotonic_time(millisecond)}),
    ok.

%% When the target (re)joined, for slow start; `undefined`: long ago.
rejoined_at(Id) ->
    try ets:lookup(?REJOINED, Id) of
        [{_, Ms}] -> Ms;
        [] -> undefined
    catch error:badarg -> undefined
    end.

%% The target left the routing table.
forget(Id) -> gen_server:cast(?MODULE, {forget, Id}).

%% ---------------------------------------------------- in-flight requests

inflight_start(Id, Socket) ->
    ets:insert(?INFLIGHT, {Id, Socket, self()}),
    ok.

inflight_end(Id, Socket) ->
    ets:delete_object(?INFLIGHT, {Id, Socket, self()}),
    ok.

%% Closes the sockets of every request waiting on the target. They are
%% blocked reading, and see `closed`.
abort(Id) ->
    Entries = ets:take(?INFLIGHT, Id),
    Now = erlang:monotonic_time(millisecond),
    %% Recorded first, so the request that sees its socket close can tell it
    %% from a node failing.
    lists:foreach(fun({_, Socket, _}) ->
        ets:insert(?ABORTED, {Socket, Now}),
        gen_tcp:close(Socket)
    end, Entries),
    case length(Entries) of
        0 -> ok;
        N -> edge_proxy_metrics:add({inflight_aborted}, N)
    end,
    length(Entries).

%% Was this socket closed by `abort/1`? (Asked once, by the request that
%% was waiting on it.)
take_aborted(Socket) ->
    try ets:take(?ABORTED, Socket) of
        [_] -> true;
        [] -> false
    catch error:badarg -> false
    end.

%% --------------------------------------------------------- retry budget

%% Counts a request, for the budget.
note_request() ->
    Sec = erlang:monotonic_time(second),
    try ets:update_counter(?WINDOW, Sec, {2, 1}, {Sec, 0, 0}), ok
    catch error:badarg -> ok
    end.

%% May one more request be retried on another target? Grants it (counting it)
%% if retries over the last 10 seconds are under `retry_budget_percent` of
%% the requests in that time, or under `retry_budget_min`.
allow_retry() ->
    Now = erlang:monotonic_time(second),
    {Requests, Retries} = lists:foldl(fun(Sec, {Rq, Rt}) ->
        case ets:lookup(?WINDOW, Sec) of
            [{_, A, B}] -> {Rq + A, Rt + B};
            [] -> {Rq, Rt}
        end
    end, {0, 0}, lists:seq(Now - ?WINDOW_SECONDS + 1, Now)),
    Allowed = max(edge_proxy_config:get(retry_budget_min),
                  Requests * edge_proxy_config:get(retry_budget_percent) / 100),
    case Retries + 1 =< Allowed of
        true ->
            ets:update_counter(?WINDOW, Now, {3, 1}, {Now, 0, 0}),
            true;
        false ->
            false
    end.

%% --------------------------------------------------------------- the owner

handle_cast({fail, #{id := Id} = Target}, S) ->
    Threshold = edge_proxy_config:get(breaker_failures),
    case ets:lookup(?BREAKERS, Id) of
        [{_, open, _, _}] -> {noreply, S};
        [{_, failing, N}] when N + 1 >= Threshold -> {noreply, open(Target, S)};
        [{_, failing, N}] -> ets:insert(?BREAKERS, {Id, failing, N + 1}), {noreply, S};
        [] when Threshold =< 1 -> {noreply, open(Target, S)};
        [] -> ets:insert(?BREAKERS, {Id, failing, 1}), {noreply, S}
    end;
handle_cast({ok, Id}, S) ->
    case ets:lookup(?BREAKERS, Id) of
        [{_, failing, _}] -> ets:delete(?BREAKERS, Id);
        _ -> ok
    end,
    {noreply, S};
handle_cast({eject, Target}, S) ->
    side_effects(Target),
    {noreply, S};
handle_cast({forget, Id}, #state{open = Open} = S) ->
    ets:delete(?BREAKERS, Id),
    ets:delete(?REJOINED, Id),
    ets:delete(?HISTORY, Id),
    ets:delete(?EJECTED, Id),
    {noreply, S#state{open = maps:remove(Id, Open)}}.

%% The breaker opens: stop sending, abort what is in flight, close idle
%% connections, and start probing after the cooldown.
open(#{id := Id} = Target, #state{open = Open} = S) ->
    Cooldown = next_cooldown(Id),
    ets:insert(?BREAKERS, {Id, open, Cooldown, 0}),
    edge_proxy_metrics:inc({breaker, opened}),
    logger:warning("edge: target ~ts taken out of rotation after repeated failures "
                   "(probing again in ~b ms)", [Id, Cooldown]),
    side_effects(Target),
    erlang:send_after(Cooldown, self(), {probe, Id}),
    S#state{open = Open#{Id => Target}}.

%% The first time, the base cooldown. A target that was let back in and fails
%% again within `breaker_max_cooldown_ms` of it is out for twice as long as
%% last time (up to the maximum): a probe is only a connect, and an instance
%% that accepts connections and then says nothing passes it every time.
next_cooldown(Id) ->
    Base = edge_proxy_config:get(breaker_cooldown_ms),
    Max = edge_proxy_config:get(breaker_max_cooldown_ms),
    case ets:lookup(?HISTORY, Id) of
        [{_, Previous, ClosedAt}] ->
            case erlang:monotonic_time(millisecond) - ClosedAt < Max of
                true -> min(Previous * 2, Max);
                false -> Base
            end;
        [] -> Base
    end.

side_effects(#{id := Id, host := Host, port := Port}) ->
    abort(Id),
    edge_proxy_pool:purge(Host, Port),
    %% Connections that can't be moved are told to reconnect.
    edge_proxy_conns:going_away_all(Id),
    ok.

handle_info({probe, Id}, #state{open = Open} = S) ->
    case maps:find(Id, Open) of
        {ok, #{host := Host, port := Port}} ->
            Self = self(),
            spawn(fun() ->
                Result = probe(Host, Port),
                Self ! {probe_result, Id, Result}
            end);
        error -> ok
    end,
    {noreply, S};
handle_info({probe_result, Id, Result}, #state{open = Open} = S) ->
    case {ets:lookup(?BREAKERS, Id), maps:is_key(Id, Open)} of
        {[{_, open, Cooldown, Successes}], true} ->
            {noreply, probed(Id, Result, Cooldown, Successes, S)};
        _ -> {noreply, S}
    end;
handle_info(sweep, S) ->
    S1 = sweep(S),
    erlang:send_after(?SWEEP_MS, self(), sweep),
    {noreply, S1};
handle_info(_, S) -> {noreply, S}.

probed(Id, ok, Cooldown, Successes, #state{open = Open} = S) ->
    Needed = edge_proxy_config:get(breaker_successes),
    case Successes + 1 >= Needed of
        true ->
            %% Let back in - slowly - and remember how long it was out.
            ets:delete(?BREAKERS, Id),
            ets:insert(?HISTORY, {Id, Cooldown, erlang:monotonic_time(millisecond)}),
            rejoin(Id),
            edge_proxy_metrics:inc({breaker, closed}),
            logger:info("edge: target ~ts is answering again; taking traffic (slow start)", [Id]),
            S#state{open = maps:remove(Id, Open)};
        false ->
            ets:insert(?BREAKERS, {Id, open, Cooldown, Successes + 1}),
            erlang:send_after(edge_proxy_config:get(probe_interval_ms), self(), {probe, Id}),
            S
    end;
probed(Id, fail, Cooldown, _Successes, S) ->
    %% Still down - or flapping. Wait longer next time.
    Next = min(Cooldown * 2, edge_proxy_config:get(breaker_max_cooldown_ms)),
    ets:insert(?BREAKERS, {Id, open, Next, 0}),
    edge_proxy_metrics:inc({breaker, probe_failed}),
    erlang:send_after(Next, self(), {probe, Id}),
    S.

%% A plain TCP connect: is anything listening and reachable?
probe(Host, Port) ->
    Addr = case inet:parse_address(binary_to_list(Host)) of
        {ok, Ip} -> Ip;
        {error, _} -> binary_to_list(Host)
    end,
    case gen_tcp:connect(Addr, Port, [binary, {active, false}],
                         edge_proxy_config:get(probe_timeout_ms)) of
        {ok, Socket} -> gen_tcp:close(Socket), ok;
        {error, _} -> fail
    end.

%% Housekeeping: old budget buckets, in-flight entries whose request process
%% died without saying, and breaker state for targets that are gone.
sweep(#state{open = Open} = S) ->
    Now = erlang:monotonic_time(second),
    [ets:delete(?WINDOW, Sec) || {Sec, _, _} <- ets:tab2list(?WINDOW), Sec < Now - 2 * ?WINDOW_SECONDS],
    [ets:delete_object(?INFLIGHT, Entry) || {_, _, Pid} = Entry <- ets:tab2list(?INFLIGHT),
                                            not is_process_alive(Pid)],
    Live = sets:from_list([Id || {_, _, Ts} <- edge_proxy_table:groups(), #{id := Id} <- Ts]),
    Gone = fun(Id) -> not sets:is_element(Id, Live) end,
    [ets:delete(?BREAKERS, element(1, Row)) || Row <- ets:tab2list(?BREAKERS), Gone(element(1, Row))],
    [ets:delete(?REJOINED, Id) || {Id, _} <- ets:tab2list(?REJOINED), Gone(Id)],
    [ets:delete(?HISTORY, Id) || {Id, _, _} <- ets:tab2list(?HISTORY), Gone(Id)],
    [ets:delete(?EJECTED, Id) || {Id} <- ets:tab2list(?EJECTED), Gone(Id)],
    NowMs = erlang:monotonic_time(millisecond),
    [ets:delete(?ABORTED, Socket) || {Socket, At} <- ets:tab2list(?ABORTED), NowMs - At > 60000],
    S#state{open = maps:filter(fun(Id, _) -> not Gone(Id) end, Open)}.
