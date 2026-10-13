%% One client connection, one request (docs/edge-tls.md §Requests).
%%
%% HTTPS: after the handshake, the request must be for the name the TLS
%% certificate was chosen by - a client that sent no SNI, or a name the
%% edge has no certificate for (so got the default one), or a Host that
%% differs from its SNI gets 421 Misdirected Request; nothing is
%% forwarded on another customer's certificate. Otherwise the host's
%% route is looked up and the request handed to `edge_proxy_forward`.
%%
%% HTTP: `/.well-known/acme-challenge/<token>` is answered (any host -
%% the CA asks over plain HTTP, and never follows a redirect to a name we
%% can't yet serve); everything else is redirected to HTTPS.
-module(edge_proxy_conn).

-export([https/2, http/2, read_head/1, respond/4, host/1]).

-define(HANDSHAKE_TIMEOUT_MS, 10000).
-define(HEAD_TIMEOUT_MS, 10000).
-define(MAX_HEADERS, 100).
-define(MAX_LINE, 16384).
-define(CHALLENGE_PREFIX, "/.well-known/acme-challenge/").

https(Socket, Opts) ->
    case ssl:handshake(Socket, ?HANDSHAKE_TIMEOUT_MS) of
        {ok, S} ->
            Conn = {ssl, S},
            Sni = sni(S),
            case read_head(Conn) of
                {ok, Head} -> serve_https(Conn, Sni, Head, Opts);
                {error, bad_request} -> respond(Conn, 400, [], <<"Bad Request\n">>);
                {error, _} -> ok
            end,
            ssl:close(S);
        {error, _} ->
            ok
    end.

serve_https(Conn, Sni, Head, Opts) ->
    case {edge_proxy_store:has_cert(Sni), host(Head)} of
        {false, _} ->
            respond(Conn, 421, [], <<"Misdirected Request: no certificate for this name\n">>);
        {true, undefined} ->
            respond(Conn, 400, [], <<"Bad Request: no Host\n">>);
        {true, Host} when Host =/= Sni ->
            respond(Conn, 421, [], <<"Misdirected Request: Host does not match the TLS server name\n">>);
        {true, Host} ->
            case edge_proxy_routes:lookup(Host, maps:get(route_ttl_ms, Opts, 5000)) of
                {ok, Upstream} ->
                    edge_proxy_forward:forward(Conn, Head, Upstream, peer(Conn));
                {error, unknown} ->
                    respond(Conn, 404, [], <<"No app is running for ", Host/binary, "\n">>);
                {error, unavailable} ->
                    respond(Conn, 503, [{<<"Retry-After">>, <<"5">>}],
                            <<"Service Unavailable\n">>)
            end
    end.

http(Socket, _Opts) ->
    Conn = {gen_tcp, Socket},
    case read_head(Conn) of
        {ok, #{path := <<?CHALLENGE_PREFIX, Token/binary>>}} when Token =/= <<>> ->
            case edge_proxy_routes:challenge(Token) of
                {ok, KeyAuth} ->
                    respond(Conn, 200, [{<<"Content-Type">>, <<"text/plain">>}], KeyAuth);
                {error, nil} ->
                    respond(Conn, 404, [], <<"Not Found\n">>)
            end;
        {ok, Head} ->
            case host(Head) of
                undefined -> respond(Conn, 400, [], <<"Bad Request: no Host\n">>);
                Host ->
                    Location = <<"https://", Host/binary, (maps:get(path, Head))/binary>>,
                    respond(Conn, 301, [{<<"Location">>, Location}], <<>>)
            end;
        {error, bad_request} ->
            respond(Conn, 400, [], <<"Bad Request\n">>);
        {error, _} ->
            ok
    end,
    gen_tcp:close(Socket).

%% ---------------------------------------------------------------- HTTP

%% The request line and headers, parsed by the runtime's own HTTP packet
%% decoder; the socket is left in raw mode with any body bytes still
%% unread. `#{method, path, version, headers}`, headers in order with
%% their names as sent (well-known ones in canonical case).
read_head(Conn) ->
    setopts(Conn, [{packet, http_bin}, {packet_size, ?MAX_LINE}]),
    Deadline = erlang:monotonic_time(millisecond) + ?HEAD_TIMEOUT_MS,
    case recv(Conn, Deadline) of
        {ok, {http_request, Method, {abs_path, Path}, Version}} ->
            headers(Conn, Deadline, #{method => method(Method), path => Path,
                                      version => Version}, [], 0);
        {ok, {http_request, _, _, _}} -> {error, bad_request};
        {ok, {http_error, _}} -> {error, bad_request};
        {ok, _} -> {error, bad_request};
        {error, _} = E -> E
    end.

headers(_, _, _, _, Count) when Count > ?MAX_HEADERS ->
    {error, bad_request};
headers(Conn, Deadline, Head, Acc, Count) ->
    case recv(Conn, Deadline) of
        {ok, {http_header, _, Name, _, Value}} ->
            headers(Conn, Deadline, Head, [{header_name(Name), Value} | Acc], Count + 1);
        {ok, http_eoh} ->
            setopts(Conn, [{packet, raw}]),
            {ok, Head#{headers => lists:reverse(Acc)}};
        {ok, _} -> {error, bad_request};
        {error, _} = E -> E
    end.

recv(Conn, Deadline) ->
    case Deadline - erlang:monotonic_time(millisecond) of
        Left when Left =< 0 -> {error, timeout};
        Left ->
            case Conn of
                {ssl, S} -> ssl:recv(S, 0, Left);
                {gen_tcp, S} -> gen_tcp:recv(S, 0, Left)
            end
    end.

%% The Host header, lowercased, without a port or trailing dot.
host(#{headers := Headers}) ->
    case [V || {N, V} <- Headers, string:lowercase(N) =:= <<"host">>] of
        [Value | _] ->
            [Name | _] = binary:split(string:lowercase(Value), <<":">>),
            case string:trim(Name, trailing, ".") of
                <<>> -> undefined;
                Trimmed -> Trimmed
            end;
        [] -> undefined
    end.

respond(Conn, Status, Headers, Body) ->
    Lines = [[N, <<": ">>, V, <<"\r\n">>] || {N, V} <- Headers],
    send(Conn, [<<"HTTP/1.1 ">>, integer_to_binary(Status), <<" ">>, reason(Status), <<"\r\n">>,
                Lines,
                <<"Content-Length: ">>, integer_to_binary(byte_size(Body)), <<"\r\n">>,
                <<"Connection: close\r\n\r\n">>, Body]).

reason(200) -> <<"OK">>;
reason(301) -> <<"Moved Permanently">>;
reason(400) -> <<"Bad Request">>;
reason(404) -> <<"Not Found">>;
reason(421) -> <<"Misdirected Request">>;
reason(502) -> <<"Bad Gateway">>;
reason(503) -> <<"Service Unavailable">>;
reason(504) -> <<"Gateway Timeout">>.

send({ssl, S}, Data) -> ssl:send(S, Data);
send({gen_tcp, S}, Data) -> gen_tcp:send(S, Data).

setopts({ssl, S}, Opts) -> ssl:setopts(S, Opts);
setopts({gen_tcp, S}, Opts) -> inet:setopts(S, Opts).

sni(S) ->
    case ssl:connection_information(S, [sni_hostname]) of
        {ok, [{sni_hostname, Name}]} ->
            string:lowercase(string:trim(unicode:characters_to_binary(Name), trailing, "."));
        _ -> undefined
    end.

peer({ssl, S}) -> peer_address(ssl:peername(S));
peer({gen_tcp, S}) -> peer_address(inet:peername(S)).

peer_address({ok, {Ip, _}}) -> list_to_binary(inet:ntoa(Ip));
peer_address(_) -> <<"unknown">>.

method(M) when is_atom(M) -> atom_to_binary(M);
method(M) -> M.

header_name(N) when is_atom(N) -> atom_to_binary(N);
header_name(N) -> N.
