%% Glue between `edge_proxy.gleam` and the Erlang side of the edge.
-module(edge_proxy_ffi).

-export([start_sup/1, https_port/0, http_port/0, metrics_port/0]).

%% `Config` is an `edge_proxy.Config` record (a tuple: keep in step).
start_sup({config, HttpsPort, HttpPort, Nodes, MetricsPort, DrainTimeoutMs, UpgradeIdleMs,
           UpstreamTimeoutMs, RetryAfterSeconds, AffinitySecret, Tuning}) ->
    {ok, _} = application:ensure_all_started(ssl),
    {ok, _} = application:ensure_all_started(cowboy),
    _ = edge_proxy_config:defaults(),    % loads the module: the names below are its atoms
    edge_proxy_config:set(maps:merge(
        #{drain_timeout_ms => DrainTimeoutMs,
          upgrade_idle_ms => UpgradeIdleMs,
          upstream_timeout_ms => UpstreamTimeoutMs,
          retry_after_seconds => RetryAfterSeconds},
        maps:from_list([{binary_to_existing_atom(K), V} || {K, V} <- Tuning]))),
    edge_proxy_affinity:set_secret(case AffinitySecret of
        {some, Secret} -> Secret;
        none ->
            logger:warning("edge: GOOEY_EDGE_AFFINITY_SECRET is not set; using a random one "
                           "- reconnect affinity only holds within this edge"),
            edge_proxy_affinity:random_secret()
    end),
    Metrics = case MetricsPort of {some, P} -> P; none -> undefined end,
    case edge_proxy_sup:start_link(#{https_port => HttpsPort, http_port => HttpPort,
                                     control_plane_nodes => Nodes, metrics_port => Metrics}) of
        {ok, Pid} -> {ok, Pid};
        {error, Reason} -> {error, Reason}
    end.

https_port() -> edge_proxy_https:port().
http_port() -> edge_proxy_listener:port(http).
metrics_port() -> edge_proxy_listener:port(metrics).
