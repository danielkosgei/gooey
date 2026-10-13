%% The HTTPS listener: ranch accepting TLS, `edge_proxy_tls` per
%% connection, cowboy speaking HTTP/1.1 or HTTP/2 over it, and
%% `edge_proxy_router` as the only middleware.
-module(edge_proxy_https).

-export([child_spec/2, tls_options/0, port/0]).

-define(REF, edge_proxy_https).

child_spec(Port, _Opts) ->
    TransOpts = #{
        socket_opts => [{port, Port} | tls_options()],
        connection_type => supervisor,
        num_acceptors => 16,
        max_connections => 100000
    },
    ProtoOpts = #{
        env => #{},
        middlewares => [edge_proxy_router],
        stream_handlers => [cowboy_stream_h],
        connection_type => supervisor,
        %% A client that opens a connection and says nothing, or starts a
        %% request and stalls, doesn't hold a slot.
        request_timeout => 10000,
        idle_timeout => 60000,
        dynamic_buffer => true
    },
    ranch:child_spec(?REF, ranch_ssl, TransOpts, edge_proxy_tls, ProtoOpts).

%% The port actually bound (tests listen on port 0).
port() -> ranch:get_port(?REF).

%% TLS 1.3 and 1.2 only; for 1.2, forward-secret AEAD suites only. ALPN
%% offers HTTP/2 first, then HTTP/1.1. The listener's own certificate is the
%% default (self-signed, for no real name); `sni_fun` swaps in the real one
%% when the client asked for a name that has one.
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
     {alpn_preferred_protocols, [<<"h2">>, <<"http/1.1">>]},
     {certs_keys, edge_proxy_store:default_certs_keys()},
     {sni_fun, fun edge_proxy_store:sni/1}].
