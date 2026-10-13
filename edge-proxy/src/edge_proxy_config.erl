%% The edge's settings, read on the request path from `persistent_term`
%% (a lookup, no process). `edge_proxy_ffi:start_sup/1` sets them from the
%% Gleam `Config` before anything starts.
-module(edge_proxy_config).

-export([set/1, get/1, defaults/0]).

defaults() ->
    #{
        %% How long a client is told to wait when an app has no ready target.
        retry_after_seconds => 5,
        %% How long a draining target may keep its upgraded connections
        %% (WebSockets) before they're closed with 1001 "going away".
        drain_timeout_ms => 300000,
        %% An upgraded connection with no traffic either way for this long
        %% is closed.
        upgrade_idle_ms => 600000,
        %% How long to wait for an instance's response head.
        upstream_timeout_ms => 60000,
        upstream_connect_timeout_ms => 5000,
        %% How often the drain check looks at draining targets.
        drain_check_ms => 500
    }.

set(Overrides) ->
    persistent_term:put(edge_proxy_config, maps:merge(defaults(), Overrides)).

get(Key) ->
    maps:get(Key, persistent_term:get(edge_proxy_config, defaults())).
