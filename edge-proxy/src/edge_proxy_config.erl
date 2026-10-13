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
        %% How long to wait for an instance's response head. A node that
        %% accepts and then says nothing is not a node to wait a minute on
        %% when there is another: lower it where responses are quick.
        upstream_timeout_ms => 60000,
        %% How long to wait to connect: a node that is gone (a stopped VM, a
        %% partition) never answers the SYN, so this is how long a request
        %% can be held up by one before it is tried elsewhere.
        upstream_connect_timeout_ms => 2000,
        %% How often the drain check looks at draining targets.
        drain_check_ms => 500,

        %% --- failover (docs/edge-failover.md)
        %% A target is taken out of rotation after this many consecutive
        %% transport failures (refused, reset, timed out)...
        breaker_failures => 3,
        %% ...is left alone this long, then probed with plain TCP connects
        %% every `probe_interval_ms`; it is let back in after
        %% `breaker_successes` in a row. A failed probe doubles the wait
        %% (up to the maximum): a node that keeps flapping is probed less and
        %% less often instead of bouncing in and out.
        breaker_cooldown_ms => 3000,
        breaker_max_cooldown_ms => 30000,
        breaker_successes => 2,
        probe_interval_ms => 500,
        probe_timeout_ms => 1000,
        %% A request that failed before an answer may be tried on another
        %% target - at most this many tries in all, and retries are limited
        %% to this percentage of the requests of the last 10 seconds (but
        %% always at least `retry_budget_min` in that time - the floor is
        %% what a quiet app, or the first moments of traffic, can retry), so a
        %% failing node cannot multiply the load on the rest.
        max_attempts => 3,
        retry_budget_percent => 10,
        retry_budget_min => 20,
        %% A request body up to this size is read before the request is
        %% sent, so that it can be sent again. Larger ones are streamed and
        %% so can't be.
        body_buffer_limit => 65536,
        %% A target that comes back (marked healthy again, or let in by the
        %% breaker) takes a growing share of requests for this long.
        slow_start_ms => 10000
    }.

set(Overrides) ->
    persistent_term:put(edge_proxy_config, maps:merge(defaults(), Overrides)).

get(Key) ->
    maps:get(Key, persistent_term:get(edge_proxy_config, defaults())).
