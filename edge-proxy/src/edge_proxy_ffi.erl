%% Glue between `edge_proxy.gleam` and the Erlang side of the edge.
-module(edge_proxy_ffi).

-export([start_sup/1, https_port/0, http_port/0]).

%% `Config` is an `edge_proxy.Config` record.
start_sup({config, HttpsPort, HttpPort, Nodes, RouteTtlMs}) ->
    {ok, _} = application:ensure_all_started(ssl),
    case edge_proxy_sup:start_link(#{https_port => HttpsPort, http_port => HttpPort,
                                     control_plane_nodes => Nodes,
                                     route_ttl_ms => RouteTtlMs}) of
        {ok, Pid} -> {ok, Pid};
        {error, Reason} -> {error, Reason}
    end.

https_port() -> edge_proxy_listener:port(https).
http_port() -> edge_proxy_listener:port(http).
