%% Helpers for `edge_tls_test`: an upstream app, HTTPS clients that verify
%% the edge's certificate against Pebble's root, pebble-challtestsrv's
%% management API, and a load generator for the renewal-under-traffic
%% check. Real sockets throughout.
-module(edge_tls_test_ffi).

-export([start_upstream/0, upstream_request/0, pebble_root/0, https_get/5, https_open/4,
         https_send_get/3, https_close/1, chain_leaf/1, edge_leaf/1, challtestsrv/2,
         stop_registered/1, hammer/4, hammer_stop/1, wait_for_edge_leaf/3,
         start_edge/1, stop_edge/0]).

-define(MANAGEMENT, "https://localhost:15000").
-define(CHALLTESTSRV, "http://localhost:8055").
-define(MINICA, "test/pebble/certs/pebble.minica.pem").

%% An app answering `200 hello from the app`, reporting each request head
%% to the process that started it.
start_upstream() ->
    Owner = self(),
    {ok, L} = gen_tcp:listen(0, [binary, {active, false}, {reuseaddr, true}]),
    {ok, Port} = inet:port(L),
    Pid = spawn(fun() -> upstream_loop(L, Owner) end),
    ok = gen_tcp:controlling_process(L, Pid),
    {<<"127.0.0.1">>, Port}.

upstream_loop(L, Owner) ->
    case gen_tcp:accept(L) of
        {ok, S} ->
            Head = read_head(S, <<>>),
            Owner ! {upstream_request, Head},
            gen_tcp:send(S, <<"HTTP/1.1 200 OK\r\nContent-Length: 18\r\nConnection: close\r\n\r\n"
                              "hello from the app">>),
            gen_tcp:close(S),
            upstream_loop(L, Owner);
        {error, _} -> ok
    end.

read_head(S, Acc) ->
    case binary:match(Acc, <<"\r\n\r\n">>) of
        {_, _} -> Acc;
        nomatch ->
            case gen_tcp:recv(S, 0, 5000) of
                {ok, Data} -> read_head(S, <<Acc/binary, Data/binary>>);
                {error, _} -> Acc
            end
    end.

%% The newest head the upstream received (earlier ones are discarded).
upstream_request() ->
    receive {upstream_request, Head} -> latest(Head)
    after 5000 -> {error, nil}
    end.

latest(Head) ->
    receive {upstream_request, Newer} -> latest(Newer)
    after 0 -> {ok, Head}
    end.

%% The root Pebble signs with this run (it makes a new one every start).
pebble_root() ->
    {ok, _} = application:ensure_all_started([inets, ssl]),
    {ok, {{_, 200, _}, _, Pem}} =
        httpc:request(get, {?MANAGEMENT "/roots/0", []},
                      [{ssl, [{verify, verify_peer}, {cacertfile, ?MINICA}]}],
                      [{body_format, binary}]),
    [Der || {'Certificate', Der, not_encrypted} <- public_key:pem_decode(Pem)].

%% GET through the edge, the certificate verified against `Roots` and
%% for the name `Sni` - as a browser would. `{Status, Body, LeafDer}`.
https_get(Port, Sni, Host, Path, Roots) ->
    case https_open(Port, Sni, Roots, 5000) of
        {ok, S} ->
            R = https_send_get(S, Host, Path),
            ssl:close(S),
            R;
        {error, _} = E -> E
    end.

https_open(Port, Sni, Roots, Timeout) ->
    case ssl:connect("127.0.0.1", Port,
                     [binary, {active, false}, {verify, verify_peer}, {cacerts, Roots},
                      {server_name_indication, binary_to_list(Sni)},
                      %% Wildcards matched the way browsers do (RFC 6125).
                      {customize_hostname_check,
                       [{match_fun, public_key:pkix_verify_hostname_match_fun(https)}]},
                      {alpn_advertised_protocols, [<<"http/1.1">>]}], Timeout) of
        {ok, S} -> {ok, S};
        {error, R} -> {error, iolist_to_binary(io_lib:format("~p", [R]))}
    end.

https_send_get(S, Host, Path) ->
    {ok, Leaf} = ssl:peercert(S),
    %% `Connection: close`: the edge keeps connections alive, and this client
    %% reads until the connection ends.
    case ssl:send(S, [<<"GET ">>, Path, <<" HTTP/1.1\r\nHost: ">>, Host,
                      <<"\r\nConnection: close\r\n\r\n">>]) of
        ok ->
            Raw = recv_all(S, <<>>),
            case binary:split(Raw, <<"\r\n\r\n">>) of
                [Head, Body] ->
                    [StatusLine | _] = binary:split(Head, <<"\r\n">>),
                    [_, Code | _] = binary:split(StatusLine, <<" ">>, [global]),
                    {ok, {binary_to_integer(Code), Body, Leaf}};
                _ -> {error, <<"no response">>}
            end;
        {error, R} -> {error, iolist_to_binary(io_lib:format("~p", [R]))}
    end.

recv_all(S, Acc) ->
    case ssl:recv(S, 0, 5000) of
        {ok, Data} -> recv_all(S, <<Acc/binary, Data/binary>>);
        {error, _} -> Acc
    end.

https_close(S) -> ssl:close(S), nil.

chain_leaf(Pem) ->
    [{'Certificate', Der, not_encrypted} | _] = public_key:pem_decode(Pem),
    Der.

edge_leaf(Domain) -> edge_proxy_store:cert_der(Domain).

%% Waits until the edge serves something for `Domain` other than `Not`.
wait_for_edge_leaf(Domain, Not, TimeoutMs) when TimeoutMs > 0 ->
    case edge_proxy_store:cert_der(Domain) of
        {ok, Der} when Der =/= Not -> {ok, Der};
        _ -> timer:sleep(50), wait_for_edge_leaf(Domain, Not, TimeoutMs - 50)
    end;
wait_for_edge_leaf(_, _, _) ->
    {error, nil}.

%% POST to pebble-challtestsrv's management API (`/add-a`, `/add-caa`...).
challtestsrv(Path, Json) ->
    {ok, _} = application:ensure_all_started(inets),
    case httpc:request(post, {?CHALLTESTSRV ++ binary_to_list(Path), [], "application/json", Json},
                       [], [{body_format, binary}]) of
        {ok, {{_, 200, _}, _, _}} -> {ok, nil};
        Other -> {error, iolist_to_binary(io_lib:format("~p", [Other]))}
    end.

stop_registered(Name) ->
    case whereis(Name) of
        undefined -> nil;
        Pid ->
            Ref = monitor(process, Pid),
            exit(Pid, kill),
            receive {'DOWN', Ref, _, _, _} -> nil after 5000 -> nil end
    end.

%% Requests through the edge back to back, from a process of its own,
%% until `hammer_stop`: how a renewal looks to live traffic.
hammer(Port, Sni, Host, Roots) ->
    Owner = self(),
    spawn(fun() -> hammer_loop(Owner, Port, Sni, Host, Roots, 0, []) end).

hammer_loop(Owner, Port, Sni, Host, Roots, Ok, Failed) ->
    receive
        {stop, From} -> From ! {hammered, Ok, lists:reverse(Failed)}
    after 0 ->
        case https_get(Port, Sni, Host, <<"/">>, Roots) of
            {ok, {200, _, _}} -> hammer_loop(Owner, Port, Sni, Host, Roots, Ok + 1, Failed);
            Other ->
                Failure = iolist_to_binary(io_lib:format("~p", [Other])),
                hammer_loop(Owner, Port, Sni, Host, Roots, Ok, [Failure | Failed])
        end
    end.

%% `{Succeeded, [Failure]}`.
hammer_stop(Pid) ->
    Pid ! {stop, self()},
    receive {hammered, Ok, Failed} -> {Ok, Failed}
    after 30000 -> {0, [<<"hammer never stopped">>]}
    end.

stop_edge() ->
    case persistent_term:get(edge_tls_test_sup, undefined) of
        undefined -> nil;
        Sup ->
            persistent_term:erase(edge_tls_test_sup),
            Ref = monitor(process, Sup),
            exit(Sup, shutdown),
            receive {'DOWN', Ref, _, _, _} -> nil after 5000 -> nil end
    end.

%% The edge, in this VM, subscribed to the gateway on this node: HTTP on
%% Pebble's HTTP-01 port (5002), HTTPS on an ephemeral one (returned).
%% Any edge a failed test left behind goes first.
start_edge(HttpPort) ->
    stop_edge(),
    [stop_registered(N) || N <- [edge_proxy_store, edge_proxy_control]],
    {ok, _} = application:ensure_all_started(ssl),
    {ok, _} = application:ensure_all_started(cowboy),
    edge_proxy_config:set(#{}),
    edge_proxy_affinity:set_secret(<<"edge-tls-test-affinity-secret-0123">>),
    {ok, Sup} = edge_proxy_sup:start_link(#{https_port => 0, http_port => HttpPort,
                                            control_plane_nodes => [node()],
                                            metrics_port => undefined}),
    unlink(Sup),
    persistent_term:put(edge_tls_test_sup, Sup),
    edge_proxy_https:port().
