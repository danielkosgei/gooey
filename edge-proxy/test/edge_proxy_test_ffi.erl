%% Test helpers: certificates, a fresh store, a whole edge on ephemeral
%% ports, a stand-in control-plane gateway, an upstream app and HTTP(S)
%% clients - real sockets throughout.
-module(edge_proxy_test_ffi).

-include_lib("public_key/include/public_key.hrl").

-export([certificate/1, fresh_store/0, put_cert/3, has_no_name/0, sni_leaf/1, suspend_store/0, resume_store/0,
         start_edge/0, stop_edge/1, fake_gateway/2, start_upstream/0, upstream_request/0,
         https_get/4, https_open/2, https_send_get/3, https_close/1, http_get/3,
         tls12_only_handshake/1, tls11_handshake/1, default_cn/0, leaf_cn/1]).

%% A self-signed certificate for `Name`: `{ChainPem, KeyDer, LeafDer}`.
certificate(Name) ->
    #{cert := Der, key := Key} =
        public_key:pkix_test_root_cert(binary_to_list(Name), [{key, {namedCurve, secp256r1}}, {digest, sha256}]),
    Pem = public_key:pem_encode([{'Certificate', Der, not_encrypted}]),
    {Pem, public_key:der_encode('ECPrivateKey', Key), Der}.

%% A store of its own, unlinked from the (short-lived) test process.
fresh_store() ->
    stop_registered(edge_proxy_store),
    {ok, _} = gen_server:start({local, edge_proxy_store}, edge_proxy_store, [], []),
    nil.

put_cert(Domain, Chain, Key) ->
    case edge_proxy_store:put_cert(Domain, Chain, Key) of
        ok -> {ok, nil};
        {error, R} -> {error, R}
    end.

has_no_name() -> edge_proxy_store:has_cert(undefined).

%% What the `sni_fun` hands the TLS stack for `Name`: the leaf it would
%% serve, or `none` for "the listener's default".
sni_leaf(Name) ->
    case edge_proxy_store:sni(binary_to_list(Name)) of
        [] -> {error, nil};
        [{certs_keys, [#{cert := [Leaf | _]}]}] -> {ok, Leaf}
    end.

suspend_store() -> sys:suspend(edge_proxy_store), nil.
resume_store() -> sys:resume(edge_proxy_store), nil.

%% The whole edge, on ephemeral ports, no control plane: tests play the
%% gateway themselves. `{Sup, HttpsPort, HttpPort}`.
start_edge() ->
    %% A test that failed never reached `stop_edge`: its edge goes first.
    case persistent_term:get(edge_test_sup, undefined) of
        undefined -> ok;
        Previous -> stop_edge(Previous)
    end,
    [stop_registered(N) || N <- [edge_proxy_store, edge_proxy_control]],
    {ok, _} = application:ensure_all_started(ssl),
    process_flag(trap_exit, true),
    {ok, Sup} = edge_proxy_sup:start_link(#{https_port => 0, http_port => 0,
                                            control_plane_nodes => [],
                                            route_ttl_ms => 5000}),
    unlink(Sup),
    persistent_term:put(edge_test_sup, Sup),
    {Sup, edge_proxy_listener:port(https), edge_proxy_listener:port(http)}.

stop_edge(Sup) ->
    Ref = monitor(process, Sup),
    exit(Sup, shutdown),
    receive {'DOWN', Ref, _, _, _} -> nil after 5000 -> nil end.

%% Answers the edge's lookups: `Routes` host -> {Host, Port},
%% `Challenges` token -> key authorization. Installed as the edge's
%% gateway.
fake_gateway(Routes, Challenges) ->
    Pid = spawn(fun() -> gateway_loop(maps:from_list(Routes), maps:from_list(Challenges)) end),
    edge_proxy_store:set_gateway(Pid),
    nil.

gateway_loop(Routes, Challenges) ->
    receive
        {gooey_edge, route, Reply, Ref, Host} ->
            Reply ! {gooey_edge_route, Ref, case maps:find(Host, Routes) of
                {ok, Up} -> {ok, Up};
                error -> {error, <<"unknown">>}
            end};
        {gooey_edge, challenge, Reply, Ref, Token} ->
            Reply ! {gooey_edge_challenge_reply, Ref, case maps:find(Token, Challenges) of
                {ok, K} -> {ok, K};
                error -> {error, nil}
            end}
    end,
    gateway_loop(Routes, Challenges).

%% An app: answers every request `200 hello`, and sends what it received
%% (request line and headers) to the process that started it.
start_upstream() ->
    Self = self(),
    {ok, L} = gen_tcp:listen(0, [binary, {active, false}, {reuseaddr, true}]),
    {ok, Port} = inet:port(L),
    Pid = spawn(fun() -> upstream_loop(L, Self) end),
    ok = gen_tcp:controlling_process(L, Pid),
    {<<"127.0.0.1">>, Port}.

upstream_loop(L, Owner) ->
    case gen_tcp:accept(L) of
        {ok, S} ->
            Head = read_until_blank(S, <<>>),
            Owner ! {upstream_request, Head},
            gen_tcp:send(S, <<"HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello">>),
            gen_tcp:close(S),
            upstream_loop(L, Owner);
        {error, _} -> ok
    end.

read_until_blank(S, Acc) ->
    case binary:match(Acc, <<"\r\n\r\n">>) of
        {_, _} -> Acc;
        nomatch ->
            case gen_tcp:recv(S, 0, 5000) of
                {ok, Data} -> read_until_blank(S, <<Acc/binary, Data/binary>>);
                {error, _} -> Acc
            end
    end.

upstream_request() ->
    receive {upstream_request, Head} -> {ok, Head}
    after 5000 -> {error, nil}
    end.

%% GET over TLS. `Sni`: `{some, Name}` or `none`. Returns
%% `{Status, Body, LeafDer, Alpn}`.
https_get(Port, Sni, Host, Path) ->
    case https_open(Port, Sni) of
        {ok, S} ->
            Result = https_send_get(S, Host, Path),
            ssl:close(S),
            Result;
        {error, R} -> {error, R}
    end.

https_open(Port, Sni) ->
    SniOpt = case Sni of
        {some, Name} -> [{server_name_indication, binary_to_list(Name)}];
        none -> [{server_name_indication, disable}]
    end,
    case ssl:connect("127.0.0.1", Port,
                     [binary, {active, false}, {verify, verify_none},
                      {alpn_advertised_protocols, [<<"h2">>, <<"http/1.1">>]} | SniOpt], 5000) of
        {ok, S} -> {ok, S};
        {error, R} -> {error, list_to_binary(io_lib:format("~p", [R]))}
    end.

https_send_get(S, Host, Path) ->
    {ok, LeafDer} = ssl:peercert(S),
    Alpn = case ssl:negotiated_protocol(S) of {ok, P} -> P; _ -> <<>> end,
    ok = ssl:send(S, [<<"GET ">>, Path, <<" HTTP/1.1\r\nHost: ">>, Host,
                      <<"\r\nX-Forwarded-For: 6.6.6.6\r\nUser-Agent: edge-test\r\n\r\n">>]),
    {Status, Body} = parse_response(recv_all(fun(T) -> ssl:recv(S, 0, T) end, <<>>)),
    {ok, {Status, Body, LeafDer, Alpn}}.

https_close(S) -> ssl:close(S), nil.

%% GET over plain HTTP: `{Status, Location, Body}`.
http_get(Port, Host, Path) ->
    {ok, S} = gen_tcp:connect("127.0.0.1", Port, [binary, {active, false}], 5000),
    ok = gen_tcp:send(S, [<<"GET ">>, Path, <<" HTTP/1.1\r\nHost: ">>, Host, <<"\r\n\r\n">>]),
    Raw = recv_all(fun(T) -> gen_tcp:recv(S, 0, T) end, <<>>),
    gen_tcp:close(S),
    {Status, Body} = parse_response(Raw),
    Location = case re:run(Raw, <<"\r\nLocation: ([^\r]*)\r\n">>, [{capture, [1], binary}]) of
        {match, [L]} -> L;
        nomatch -> <<>>
    end,
    {Status, Location, Body}.

recv_all(Recv, Acc) ->
    case Recv(5000) of
        {ok, Data} -> recv_all(Recv, <<Acc/binary, Data/binary>>);
        {error, _} -> Acc
    end.

parse_response(Raw) ->
    case binary:split(Raw, <<"\r\n\r\n">>) of
        [Head, Body] ->
            [StatusLine | _] = binary:split(Head, <<"\r\n">>),
            [_, Code | _] = binary:split(StatusLine, <<" ">>, [global]),
            {binary_to_integer(Code), Body};
        _ -> {0, Raw}
    end.

%% Whether a client that offers only `Version` gets a handshake.
%% The client offers every suite it has for that version, so a refusal
%% is the server's.
tls12_only_handshake(Port) -> handshake_with(Port, 'tlsv1.2').
tls11_handshake(Port) -> handshake_with(Port, 'tlsv1.1').

handshake_with(Port, Version) ->
    case ssl:connect("127.0.0.1", Port, [binary, {active, false}, {verify, verify_none},
                                         {versions, [Version]},
                                         {ciphers, ssl:cipher_suites(all, Version)},
                                         {server_name_indication, "x.example"}], 5000) of
        {ok, S} -> {ok, Proto} = ssl:connection_information(S, [protocol]),
                   ssl:close(S), {ok, atom_to_binary(element(2, hd(Proto)))};
        {error, Reason} -> {error, list_to_binary(io_lib:format("~p", [Reason]))}
    end.

default_cn() -> <<"gooey edge default">>.

leaf_cn(Der) ->
    #'OTPCertificate'{tbsCertificate = Tbs} = public_key:pkix_decode_cert(Der, otp),
    {rdnSequence, Rdns} = Tbs#'OTPTBSCertificate'.subject,
    hd([value(V) || [{'AttributeTypeAndValue', {2,5,4,3}, V}] <- Rdns]).

value({utf8String, V}) -> V;
value({printableString, V}) -> list_to_binary(V);
value(V) when is_list(V) -> list_to_binary(V);
value(V) -> V.

stop_registered(Name) ->
    case whereis(Name) of
        undefined -> ok;
        Pid ->
            Ref = monitor(process, Pid),
            exit(Pid, kill),
            receive {'DOWN', Ref, _, _, _} -> ok after 5000 -> ok end
    end.

