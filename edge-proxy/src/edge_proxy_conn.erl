%% The plain-HTTP listeners' connections, one request each.
%%
%% :80 - `/.well-known/acme-challenge/<token>` is answered (any host: the
%% CA asks over plain HTTP, and never follows a redirect to a name that
%% can't be served yet); everything else is redirected to HTTPS.
%%
%% metrics - `GET /metrics`.
-module(edge_proxy_conn).

-export([http/1, metrics/1]).

-define(HEAD_TIMEOUT_MS, 10000).
-define(MAX_HEADERS, 100).
-define(MAX_LINE, 16384).
-define(CHALLENGE_PREFIX, "/.well-known/acme-challenge/").

http(Socket) ->
    case read_head(Socket) of
        {ok, #{path := <<?CHALLENGE_PREFIX, Token/binary>>}} when Token =/= <<>> ->
            case edge_proxy_acme:challenge(Token) of
                {ok, KeyAuth} ->
                    respond(Socket, 200, [{<<"Content-Type">>, <<"text/plain">>}], KeyAuth);
                {error, nil} ->
                    respond(Socket, 404, [], <<"Not Found\n">>)
            end;
        {ok, Head} ->
            case host(Head) of
                undefined -> respond(Socket, 400, [], <<"Bad Request: no Host\n">>);
                Host ->
                    Location = <<"https://", Host/binary, (maps:get(path, Head))/binary>>,
                    respond(Socket, 301, [{<<"Location">>, Location}], <<>>)
            end;
        {error, bad_request} -> respond(Socket, 400, [], <<"Bad Request\n">>);
        {error, _} -> ok
    end,
    gen_tcp:close(Socket).

metrics(Socket) ->
    case read_head(Socket) of
        {ok, #{method := <<"GET">>, path := <<"/metrics">>}} ->
            respond(Socket, 200, [{<<"Content-Type">>, <<"text/plain; version=0.0.4">>}],
                    edge_proxy_metrics:render());
        {ok, _} -> respond(Socket, 404, [], <<"Not Found\n">>);
        {error, _} -> ok
    end,
    gen_tcp:close(Socket).

%% The request line and headers, parsed by the runtime's HTTP packet
%% decoder. `#{method, path, headers}`.
read_head(Socket) ->
    inet:setopts(Socket, [{packet, http_bin}, {packet_size, ?MAX_LINE}]),
    Deadline = erlang:monotonic_time(millisecond) + ?HEAD_TIMEOUT_MS,
    case recv(Socket, Deadline) of
        {ok, {http_request, Method, {abs_path, Path}, _Version}} ->
            headers(Socket, Deadline, #{method => method(Method), path => Path}, [], 0);
        {ok, _} -> {error, bad_request};
        {error, _} = E -> E
    end.

headers(_, _, _, _, Count) when Count > ?MAX_HEADERS -> {error, bad_request};
headers(Socket, Deadline, Head, Acc, Count) ->
    case recv(Socket, Deadline) of
        {ok, {http_header, _, Name, _, Value}} ->
            headers(Socket, Deadline, Head, [{header_name(Name), Value} | Acc], Count + 1);
        {ok, http_eoh} -> {ok, Head#{headers => lists:reverse(Acc)}};
        {ok, _} -> {error, bad_request};
        {error, _} = E -> E
    end.

recv(Socket, Deadline) ->
    case Deadline - erlang:monotonic_time(millisecond) of
        Left when Left =< 0 -> {error, timeout};
        Left -> gen_tcp:recv(Socket, 0, Left)
    end.

%% The Host header, lowercased, without a port or trailing dot.
host(#{headers := Headers}) ->
    case [V || {N, V} <- Headers, N =:= <<"host">>] of
        [Value | _] ->
            [Name | _] = binary:split(string:lowercase(Value), <<":">>),
            case string:trim(Name, trailing, ".") of
                <<>> -> undefined;
                Trimmed -> Trimmed
            end;
        [] -> undefined
    end.

respond(Socket, Status, Headers, Body) ->
    Lines = [[N, <<": ">>, V, <<"\r\n">>] || {N, V} <- Headers],
    gen_tcp:send(Socket, [<<"HTTP/1.1 ">>, integer_to_binary(Status), <<" ">>, reason(Status),
                          <<"\r\n">>, Lines,
                          <<"Content-Length: ">>, integer_to_binary(iolist_size(Body)), <<"\r\n">>,
                          <<"Connection: close\r\n\r\n">>, Body]).

reason(200) -> <<"OK">>;
reason(301) -> <<"Moved Permanently">>;
reason(400) -> <<"Bad Request">>;
reason(404) -> <<"Not Found">>.

method(M) when is_atom(M) -> atom_to_binary(M);
method(M) -> M.

header_name(N) when is_atom(N) -> string:lowercase(atom_to_binary(N));
header_name(N) -> string:lowercase(N).
