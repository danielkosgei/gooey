%% A listening socket and its accept loop: `https` (TLS, certificate per
%% SNI name) or `http` (ACME HTTP-01 answers and redirects to HTTPS).
%% Each accepted connection gets its own process, not linked to this one:
%% a listener restart doesn't drop connections in flight.
-module(edge_proxy_listener).

-export([start_link/3, port/1, tls_options/0]).
-export([init/4]).

-define(HANDOVER_TIMEOUT_MS, 5000).

start_link(Kind, Port, Opts) ->
    proc_lib:start_link(?MODULE, init, [self(), Kind, Port, Opts]).

%% The port actually bound (tests listen on port 0).
port(Kind) ->
    [{_, Port}] = ets:lookup(edge_proxy_meta, {port, Kind}),
    Port.

init(Parent, Kind, Port, Opts) ->
    Common = [binary, {active, false}, {reuseaddr, true}, {backlog, 1024}, {nodelay, true}],
    Listen = case Kind of
        https -> ssl:listen(Port, Common ++ tls_options());
        http -> gen_tcp:listen(Port, Common)
    end,
    case Listen of
        {ok, L} ->
            {ok, {_, Bound}} = case Kind of
                https -> ssl:sockname(L);
                http -> inet:sockname(L)
            end,
            ets:insert(edge_proxy_meta, {{port, Kind}, Bound}),
            proc_lib:init_ack(Parent, {ok, self()}),
            accept(Kind, L, Opts);
        {error, Reason} ->
            proc_lib:init_fail(Parent, {error, {listen, Kind, Port, Reason}}, {exit, normal})
    end.

%% TLS 1.2 and 1.3 only; for 1.2, forward-secret AEAD suites only.
%% HTTP/1.1 is the only protocol offered over ALPN - this proxy doesn't
%% speak h2. The default certificate is what the listener serves unless
%% `sni_fun` finds a real one.
tls_options() ->
    Tls12 = ssl:filter_cipher_suites(
        ssl:cipher_suites(default, 'tlsv1.2'),
        [{key_exchange, fun(ecdhe_ecdsa) -> true; (ecdhe_rsa) -> true; (_) -> false end},
         {cipher, fun(aes_128_gcm) -> true; (aes_256_gcm) -> true;
                     (chacha20_poly1305) -> true; (_) -> false end}]),
    [{versions, ['tlsv1.3', 'tlsv1.2']},
     {ciphers, ssl:cipher_suites(default, 'tlsv1.3') ++ Tls12},
     {honor_cipher_order, true},
     {secure_renegotiate, true},
     {alpn_preferred_protocols, [<<"http/1.1">>]},
     {certs_keys, edge_proxy_store:default_certs_keys()},
     {sni_fun, fun edge_proxy_store:sni/1}].

accept(https, L, Opts) ->
    case ssl:transport_accept(L) of
        {ok, Socket} ->
            handover(Socket, fun() -> edge_proxy_conn:https(Socket, Opts) end,
                     fun ssl:controlling_process/2, fun ssl:close/1),
            accept(https, L, Opts);
        {error, closed} -> exit(closed);
        {error, _} -> accept(https, L, Opts)
    end;
accept(http, L, Opts) ->
    case gen_tcp:accept(L) of
        {ok, Socket} ->
            handover(Socket, fun() -> edge_proxy_conn:http(Socket, Opts) end,
                     fun gen_tcp:controlling_process/2, fun gen_tcp:close/1),
            accept(http, L, Opts);
        {error, closed} -> exit(closed);
        {error, _} -> accept(http, L, Opts)
    end.

%% The handshake and everything after it happen in the connection's own
%% process, so a slow client never holds up the accept loop.
handover(Socket, Serve, Transfer, Close) ->
    Pid = spawn(fun() ->
        receive go -> Serve()
        after ?HANDOVER_TIMEOUT_MS -> Close(Socket)
        end
    end),
    case Transfer(Socket, Pid) of
        ok -> Pid ! go;
        {error, _} -> exit(Pid, kill), Close(Socket)
    end.
