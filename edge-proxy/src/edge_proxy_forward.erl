%% Minimal forwarding (docs/edge-tls.md §Forwarding): the request goes to
%% the one upstream the route names, with the client's address and the
%% original scheme and host in X-Forwarded-*, then the bytes are relayed
%% both ways until the upstream closes. One request per connection
%% (`Connection: close` both ways) - this is the module to replace when
%% real routing (keep-alive, pooling, load balancing) arrives; nothing
%% else depends on how it does its job.
-module(edge_proxy_forward).

-export([forward/4, upstream_headers/3]).

-define(CONNECT_TIMEOUT_MS, 5000).
-define(IDLE_TIMEOUT_MS, 60000).

%% Hop-by-hop headers (RFC 9110 §7.6.1) and anything the client could use
%% to impersonate the edge's own X-Forwarded-*: dropped, then set fresh.
-define(DROPPED, [<<"connection">>, <<"keep-alive">>, <<"proxy-connection">>, <<"te">>,
                  <<"trailer">>, <<"upgrade">>, <<"proxy-authorization">>,
                  <<"x-forwarded-for">>, <<"x-forwarded-proto">>, <<"x-forwarded-host">>,
                  <<"forwarded">>]).

forward(Conn, Head, {UpHost, UpPort}, Peer) ->
    case gen_tcp:connect(to_host(UpHost), UpPort,
                         [binary, {active, false}, {packet, raw}, {nodelay, true}],
                         ?CONNECT_TIMEOUT_MS) of
        {ok, Up} ->
            #{method := Method, path := Path} = Head,
            Headers = upstream_headers(maps:get(headers, Head), edge_proxy_conn:host(Head), Peer),
            Request = [Method, <<" ">>, Path, <<" HTTP/1.1\r\n">>,
                       [[N, <<": ">>, V, <<"\r\n">>] || {N, V} <- Headers],
                       <<"\r\n">>],
            case gen_tcp:send(Up, Request) of
                ok -> relay(Conn, Up);
                {error, _} -> edge_proxy_conn:respond(Conn, 502, [], <<"Bad Gateway\n">>)
            end,
            gen_tcp:close(Up);
        {error, _} ->
            edge_proxy_conn:respond(Conn, 502, [], <<"Bad Gateway\n">>)
    end.

upstream_headers(Headers, Host, Peer) ->
    Kept = [{N, V} || {N, V} <- Headers, not lists:member(string:lowercase(N), ?DROPPED)],
    Kept ++ [{<<"X-Forwarded-For">>, Peer},
             {<<"X-Forwarded-Proto">>, <<"https">>},
             {<<"X-Forwarded-Host">>, Host},
             {<<"Connection">>, <<"close">>}].

relay(Conn, Up) ->
    client_active(Conn),
    inet:setopts(Up, [{active, once}]),
    relay(Conn, Up, false).

%% `Answered`: the upstream has sent something, so a timeout now just
%% closes - it can't be turned into a 504 any more.
relay({_, Client} = Conn, Up, Answered) ->
    receive
        {tcp, Up, Data} ->
            case send(Conn, Data) of
                ok -> inet:setopts(Up, [{active, once}]), relay(Conn, Up, true);
                {error, _} -> ok
            end;
        {tcp_closed, Up} -> ok;
        {tcp_error, Up, _} -> ok;
        {Tag, Client, Data} when Tag =:= ssl; Tag =:= tcp ->
            _ = gen_tcp:send(Up, Data),
            client_active(Conn),
            relay(Conn, Up, Answered);
        {Closed, Client} when Closed =:= ssl_closed; Closed =:= tcp_closed -> ok;
        {Error, Client, _} when Error =:= ssl_error; Error =:= tcp_error -> ok
    after ?IDLE_TIMEOUT_MS ->
        case Answered of
            true -> ok;
            false -> edge_proxy_conn:respond(Conn, 504, [], <<"Gateway Timeout\n">>)
        end
    end.

client_active({ssl, S}) -> ssl:setopts(S, [{active, once}]);
client_active({gen_tcp, S}) -> inet:setopts(S, [{active, once}]).

send({ssl, S}, Data) -> ssl:send(S, Data);
send({gen_tcp, S}, Data) -> gen_tcp:send(S, Data).

to_host(Host) when is_binary(Host) ->
    case inet:parse_address(binary_to_list(Host)) of
        {ok, Ip} -> Ip;
        {error, _} -> binary_to_list(Host)
    end.
