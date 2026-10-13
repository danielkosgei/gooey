%% The edge's supervision tree. `rest_for_one`, in start order: the store
%% owns the ETS tables everything else reads, so if it goes everything
%% after it restarts with it (and the subscription refills the tables);
%% a listener crashing alone restarts alone.
-module(edge_proxy_sup).
-behaviour(supervisor).

-export([start_link/1]).
-export([init/1]).

%% `Opts`: https_port, http_port, control_plane_nodes, metrics_port
%% (`undefined`: no metrics listener).
start_link(Opts) ->
    supervisor:start_link(?MODULE, Opts).

init(Opts) ->
    Children = [
        #{id => store, start => {edge_proxy_store, start_link, []}},
        #{id => metrics, start => {edge_proxy_metrics, start_link, []}},
        #{id => pool, start => {edge_proxy_pool, start_link, []}},
        #{id => conns, start => {edge_proxy_conns, start_link, []}},
        #{id => health, start => {edge_proxy_health, start_link, []}},
        #{id => control,
          start => {edge_proxy_control, start_link, [maps:get(control_plane_nodes, Opts)]}},
        #{id => http,
          start => {edge_proxy_listener, start_link, [http, maps:get(http_port, Opts)]}}
    ] ++ case maps:get(metrics_port, Opts, undefined) of
        undefined -> [];
        MetricsPort ->
            [#{id => metrics_listener,
               start => {edge_proxy_listener, start_link, [metrics, MetricsPort]}}]
    end ++ [
        edge_proxy_https:child_spec(maps:get(https_port, Opts), Opts)
    ],
    {ok, {#{strategy => rest_for_one, intensity => 10, period => 10}, Children}}.
