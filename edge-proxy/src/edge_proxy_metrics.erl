%% Counters and gauges for the edge, in ETS (no process on the request
%% path), rendered as Prometheus text by `render/0` for the metrics
%% listener (`GOOEY_EDGE_METRICS_PORT`; loopback only - these name apps
%% and instances).
%%
%%   gooey_edge_requests_total{app,target,class}   requests answered by a target
%%   gooey_edge_errors_total{code}                 404/421/502/503/504 the edge itself returned
%%   gooey_edge_websockets_active{app,target}      open upgraded connections
%%   gooey_edge_websockets_total{app,target}       ever opened
%%   gooey_edge_websockets_closed_total{reason}    why they ended (going_away, idle, ...)
%%   gooey_edge_upstream_failures_total{reason}    requests that failed at an instance, by kind
%%   gooey_edge_retries_total{reason}              ...of which were tried on another target
%%   gooey_edge_retry_budget_exhausted_total       retries not made because the budget was spent
%%   gooey_edge_breaker_events_total{event}        opened, closed, probe_failed
%%   gooey_edge_inflight_aborted_total             requests cut loose when their target left rotation
%%   gooey_edge_targets_out_of_rotation            targets the edge's own breaker has open now
%%   gooey_edge_routing_*                          the table's size, versions and lag
%%   gooey_edge_pool_*                             upstream connection pool use
-module(edge_proxy_metrics).
-behaviour(gen_server).

-export([start_link/0, inc/1, add/2, gauge/2, get/1, render/0]).
-export([init/1, handle_call/3, handle_cast/2]).

-define(TABLE, edge_proxy_metrics).

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

init([]) ->
    ets:new(?TABLE, [named_table, public, set, {write_concurrency, true}]),
    {ok, nil}.

handle_call(_, _, S) -> {reply, ok, S}.
handle_cast(_, S) -> {noreply, S}.

inc(Key) -> add(Key, 1).

add(Key, N) ->
    try ets:update_counter(?TABLE, Key, N, {Key, 0}), ok
    catch error:badarg -> ok      % table not up (edge shutting down)
    end.

%% A gauge moves both ways; same table, same operation.
gauge(Key, Delta) -> add(Key, Delta).

get(Key) ->
    try ets:lookup(?TABLE, Key) of
        [{_, V}] -> V;
        [] -> 0
    catch error:badarg -> 0
    end.

%% ------------------------------------------------------------- rendering

render() ->
    Counters = lists:sort(ets:tab2list(?TABLE)),
    iolist_to_binary([
        series(requests, "gooey_edge_requests_total", "counter",
               [{[{app, A}, {target, T}, {class, C}], V} || {{requests, A, T, C}, V} <- Counters]),
        series(errors, "gooey_edge_errors_total", "counter",
               [{[{code, integer_to_binary(C)}], V} || {{error, C}, V} <- Counters]),
        series(ws_active, "gooey_edge_websockets_active", "gauge",
               [{[{app, A}, {target, T}], V} || {{ws_active, A, T}, V} <- Counters]),
        series(ws_total, "gooey_edge_websockets_total", "counter",
               [{[{app, A}, {target, T}], V} || {{ws_total, A, T}, V} <- Counters]),
        series(ws_closed, "gooey_edge_websockets_closed_total", "counter",
               [{[{reason, atom_to_binary(R)}], V} || {{ws_closed, R}, V} <- Counters]),
        series(pool, "gooey_edge_pool_total", "counter",
               [{[{event, atom_to_binary(E)}], V} || {{pool, E}, V} <- Counters]),
        series(upstream_failures, "gooey_edge_upstream_failures_total", "counter",
               [{[{reason, atom_to_binary(R)}], V} || {{upstream_failure, R}, V} <- Counters]),
        series(retries, "gooey_edge_retries_total", "counter",
               [{[{reason, atom_to_binary(R)}], V} || {{retry, R}, V} <- Counters]),
        series(budget, "gooey_edge_retry_budget_exhausted_total", "counter",
               [{[], V} || {retry_budget_exhausted, V} <- Counters]),
        series(breaker, "gooey_edge_breaker_events_total", "counter",
               [{[{event, atom_to_binary(E)}], V} || {{breaker, E}, V} <- Counters]),
        series(aborted, "gooey_edge_inflight_aborted_total", "counter",
               [{[], V} || {{inflight_aborted}, V} <- Counters]),
        gauge_line("gooey_edge_targets_out_of_rotation", [], length(open_targets())),
        routing()
    ]).

open_targets() ->
    try edge_proxy_health:open_targets() catch error:badarg -> [] end.

routing() ->
    Groups = edge_proxy_table:groups(),
    Synced = edge_proxy_table:synced_at(),
    Lag = case Synced of
        undefined -> -1;
        T -> (erlang:monotonic_time(millisecond) - T) / 1000
    end,
    [
        gauge_line("gooey_edge_routing_hosts", [], edge_proxy_table:host_count()),
        gauge_line("gooey_edge_routing_groups", [], length(Groups)),
        gauge_line("gooey_edge_routing_epoch", [], case edge_proxy_table:epoch() of undefined -> 0; E -> E end),
        [gauge_line("gooey_edge_routing_version", [{app, A}, {port, integer_to_binary(P)}], Seq)
         || {{A, P}, {_, Seq}, _} <- Groups],
        [gauge_line("gooey_edge_routing_targets", [{app, A}, {state, atom_to_binary(S)}],
                    length([x || #{state := St} <- Ts, St =:= S]))
         || {{A, _}, _, Ts} <- Groups, S <- [starting, ready, draining]],
        gauge_line("gooey_edge_routing_sync_age_seconds", [], Lag)
    ].

series(_, _, _, []) -> [];
series(_, Name, Type, Rows) ->
    [<<"# TYPE ">>, Name, <<" ">>, Type, <<"\n">>,
     [gauge_line(Name, Labels, V) || {Labels, V} <- Rows]].

gauge_line(Name, Labels, Value) ->
    [Name, labels(Labels), <<" ">>, number(Value), <<"\n">>].

labels([]) -> [];
labels(Labels) ->
    [<<"{">>, lists:join(<<",">>, [[atom_to_binary(K), <<"=\"">>, escape(V), <<"\"">>]
                                   || {K, V} <- Labels]), <<"}">>].

number(N) when is_integer(N) -> integer_to_binary(N);
number(N) when is_float(N) -> float_to_binary(N, [{decimals, 3}]).

escape(V) when is_atom(V) -> escape(atom_to_binary(V));
escape(V) -> binary:replace(binary:replace(V, <<"\\">>, <<"\\\\">>, [global]), <<"\"">>, <<"\\\"">>, [global]).
