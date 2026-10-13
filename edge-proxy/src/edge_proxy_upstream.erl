%% Speaking HTTP/1.1 to an instance (docs/edge-routing.md §Forwarding): send
%% the client's request, stream the response back. Clients may speak HTTP/1.1
%% or HTTP/2 to the edge (cowboy hides which); to the instance it is always
%% HTTP/1.1 over a pooled, kept-alive connection.
%%
%% Bodies are streamed, never collected: a request body is read from the
%% client in pieces and written to the instance as it comes (chunked, if its
%% length isn't known); a response is relayed piece by piece, framed by
%% whatever the instance used (Content-Length, chunked, or close). A client
%% that reads slowly slows the relay down (`push/3`) instead of letting it
%% pile up in memory.
%%
%% Failures before anything went to the client are returned, for the router
%% to turn into a 502/504; after the response started, the only honest
%% thing left is to cut the connection, so the request process exits with a
%% `shutdown` reason (cowboy then closes the stream without logging a
%% crash).
-module(edge_proxy_upstream).

-export([forward/3, tunnel/3, request_head/4, hop_by_hop/0]).

-define(CHUNK, 65536).
%% Messages waiting in the connection process before the relay pauses.
-define(MAX_QUEUE, 8).
-define(MAX_HEADERS, 100).

%% Never forwarded: connection-specific (RFC 9110 §7.6.1), plus what the edge
%% sets itself so a client can't pretend to be it.
-define(HOP_BY_HOP, [<<"connection">>, <<"keep-alive">>, <<"proxy-connection">>,
                     <<"proxy-authenticate">>, <<"proxy-authorization">>, <<"te">>,
                     <<"trailer">>, <<"transfer-encoding">>, <<"upgrade">>]).
-define(EDGE_OWNED, [<<"host">>, <<"content-length">>, <<"expect">>, <<"x-forwarded-for">>,
                     <<"x-forwarded-proto">>, <<"x-forwarded-host">>, <<"forwarded">>,
                     <<"x-real-ip">>, <<"x-request-id">>]).

hop_by_hop() -> ?HOP_BY_HOP.

%% =================================================== ordinary requests

%% Proxies one request/response to `Target`. `{ok, Req, Status}`: the
%% response was sent. `{{error, Reason}, Req}`: nothing was sent to the client,
%% and the router answers or tries another target (Reason: `{connect, _}`,
%% `{send, _}`, `timeout`, `closed`, `aborted` (the edge cut it: the target
%% was taken out of rotation), `bad_request`, `bad_response`).
%%
%% `Ctx` carries the request's `body`: `none`; `{buffered, Data}` - read
%% before the request was sent, so it can be sent again; or `stream` - read
%% from the client as it is sent, which can't be repeated.
%%
%% What it learns about the *node* is reported to `edge_proxy_health`: a
%% response (any status) is a success; refused, reset, closed before an
%% answer and no answer in time are failures that count towards ejecting it.
forward(Req0, Target, Ctx) ->
    Body = maps:get(body, Ctx, stream),
    Mode = case Body of
        none -> none;
        {buffered, <<>>} -> none;
        {buffered, Data} -> {length, byte_size(Data)};
        stream -> body_mode(Req0)
    end,
    %% A reused connection can turn out dead only when it's written to. A
    %% request that can be sent again and can't have had an effect is safe
    %% to send again on a new connection to the same target; anything else
    %% is left to the router (which may try another target).
    CanRetry = Body =/= stream andalso idempotent(cowboy_req:method(Req0)),
    attempt(Req0, Target, Ctx#{body => Body}, Mode, any, CanRetry).

attempt(Req0, #{id := Id, host := Host, port := Port} = Target, Ctx, Mode, Which, CanRetry) ->
    case edge_proxy_pool:checkout(Host, Port, edge_proxy_config:get(upstream_connect_timeout_ms), Which) of
        {error, Reason} ->
            edge_proxy_health:report_fail(Target),
            {{error, {connect, Reason}}, Req0};
        {ok, Sock, Origin} ->
            edge_proxy_health:inflight_start(Id, Sock),
            Result = exchange(Sock, Target, Req0, Ctx, Mode),
            edge_proxy_health:inflight_end(Id, Sock),
            case Result of
                {ok, Req1, Status} ->
                    edge_proxy_health:report_ok(Id),
                    {ok, Req1, Status};
                {error, Reason0, Req1} ->
                    %% A socket the edge itself closed - the target was taken
                    %% out of rotation while this request waited on it - is not
                    %% a failure of the node, and not a stale connection.
                    Reason = case edge_proxy_health:take_aborted(Sock) of
                        true -> aborted;
                        false -> Reason0
                    end,
                    edge_proxy_pool:discard(Sock),
                    %% (Not if the target has just been taken out of rotation:
                    %% that is what cut this connection.)
                    case Origin =:= reused andalso CanRetry andalso retryable(Reason)
                         andalso edge_proxy_health:routable(Id) of
                        true -> attempt(Req1, Target, Ctx, Mode, fresh, false);
                        false ->
                            case node_failure(Reason, Origin) of
                                true -> edge_proxy_health:report_fail(Target);
                                false -> ok
                            end,
                            {{error, Reason}, Req1}
                    end
            end
    end.

%% Errors that mean "the connection was already dead", not "the instance
%% looked at the request and failed".
retryable(closed) -> true;
retryable({send, _}) -> true;
retryable(_) -> false.

%% Does this say something about the node? A refused connection or no answer
%% does. A connection that was closed or failed to send is only evidence if
%% it was a new one: an old pooled connection may simply have been closed
%% while idle.
node_failure({connect, _}, _) -> true;
node_failure(timeout, _) -> true;
node_failure(closed, new) -> true;
node_failure({send, _}, new) -> true;
node_failure(_, _) -> false.

idempotent(<<"GET">>) -> true;
idempotent(<<"HEAD">>) -> true;
idempotent(<<"OPTIONS">>) -> true;
idempotent(_) -> false.

exchange(Sock, Target, Req0, Ctx, Mode) ->
    case request_head(Req0, Ctx, Mode, plain) of
        {error, Reason} -> {error, Reason, Req0};
        Head ->
            case gen_tcp:send(Sock, Head) of
                {error, Reason} -> {error, {send, Reason}, Req0};
                ok ->
                    case send_body(Req0, Sock, Mode, maps:get(body, Ctx, stream)) of
                        {error, Reason, Req1} -> {error, {send, Reason}, Req1};
                        {ok, Req1} -> response(Sock, Target, Req1, Ctx)
                    end
            end
    end.

response(Sock, Target, Req0, Ctx) ->
    case read_head(Sock, edge_proxy_config:get(upstream_timeout_ms)) of
        {error, Reason} -> {error, Reason, Req0};
        {ok, Version, Status, Headers} ->
            Method = cowboy_req:method(Req0),
            Framing = framing(Method, Status, Headers),
            Req1 = start_reply(Req0, Status, Headers, Framing, Ctx),
            case copy_body(Sock, Req1, Framing) of
                {ok, Leftover} ->
                    %% A connection goes back only if the response ended
                    %% exactly where its framing said, and wasn't marked to close.
                    case Leftover =:= <<>> andalso keep_alive(Version, Headers)
                         andalso Framing =/= until_close of
                        true -> edge_proxy_pool:checkin(maps:get(host, Target), maps:get(port, Target), Sock);
                        false -> edge_proxy_pool:discard(Sock)
                    end,
                    {ok, finish(Req1), Status};
                {error, Reason} ->
                    edge_proxy_pool:discard(Sock),
                    %% The client already has headers: cut the stream.
                    exit({shutdown, {upstream_failed, Reason}})
            end
    end.

keep_alive({1, 1}, Headers) -> not has_token(<<"connection">>, <<"close">>, Headers);
keep_alive(_, _) -> false.

%% ------------------------------------------------------------ the request

body_mode(Req) ->
    case cowboy_req:has_body(Req) of
        false -> none;
        true ->
            case cowboy_req:body_length(Req) of
                undefined -> chunked;
                N -> {length, N}
            end
    end.

%% The request line and headers, or `{error, bad_request}`. `plain`: a
%% normal request - connection-specific headers are dropped. `tunnel`: an
%% upgrade - `Connection: Upgrade` and the upgrade headers go through.
request_head(Req, Ctx, Mode, Kind) ->
    Method = cowboy_req:method(Req),
    Path = cowboy_req:path(Req),
    Qs = cowboy_req:qs(Req),
    Headers = forward_headers(Req, Ctx, Mode, Kind),
    case token(Method) andalso token(Path) andalso no_control(Qs)
         andalso lists:all(fun({N, V}) -> token(N) andalso no_control(V) end, Headers) of
        false -> {error, bad_request};
        true ->
            [Method, $\s, Path, case Qs of <<>> -> <<>>; _ -> [$?, Qs] end, <<" HTTP/1.1\r\n">>,
             [[N, <<": ">>, V, <<"\r\n">>] || {N, V} <- Headers], <<"\r\n">>]
    end.

%% Nothing that could end a header line or a request line early, or smuggle
%% a second one in.
no_control(Bin) ->
    binary:match(iolist_to_binary(Bin), [<<"\r">>, <<"\n">>, <<0>>]) =:= nomatch.

%% A method, path or header name: no whitespace either.
token(Bin) ->
    no_control(Bin) andalso binary:match(iolist_to_binary(Bin), [<<" ">>, <<"\t">>]) =:= nomatch.

forward_headers(Req, #{request_id := ReqId, host_header := HostHeader, client_ip := Ip,
                       host := Host}, Mode, Kind) ->
    Connection = connection_tokens(cowboy_req:headers(Req)),
    Drop = case Kind of
        plain -> ?HOP_BY_HOP ++ ?EDGE_OWNED ++ Connection;
        tunnel -> ?EDGE_OWNED ++ [<<"keep-alive">>, <<"proxy-connection">>, <<"te">>,
                                   <<"trailer">>, <<"transfer-encoding">>]
    end,
    Kept = [{N, V} || {N, V} <- maps:to_list(cowboy_req:headers(Req)),
                      not lists:member(N, Drop),
                      %% `:authority` and friends exist only in HTTP/2.
                      binary:first(N) =/= $:],
    %% Overwritten, not appended to: nothing the client says about who it
    %% is, or what it asked for, reaches the instance.
    Own = [{<<"host">>, HostHeader},
           {<<"x-forwarded-for">>, Ip},
           {<<"x-forwarded-proto">>, <<"https">>},
           {<<"x-forwarded-host">>, Host},
           {<<"x-request-id">>, ReqId}],
    Framing = case Mode of
        %% A body-carrying method with no body says so, or the instance
        %% may wait for one.
        none -> case cowboy_req:method(Req) of
                    M when M =:= <<"POST">>; M =:= <<"PUT">>; M =:= <<"PATCH">> ->
                        [{<<"content-length">>, <<"0">>}];
                    _ -> []
                end;
        chunked -> [{<<"transfer-encoding">>, <<"chunked">>}];
        {length, N} -> [{<<"content-length">>, integer_to_binary(N)}]
    end,
    Kept ++ Own ++ Framing.

connection_tokens(Headers) ->
    case maps:find(<<"connection">>, Headers) of
        {ok, V} -> [string:lowercase(T) || T <- tokens(V)];
        error -> []
    end.

tokens(Value) ->
    [string:trim(T) || T <- binary:split(Value, <<",">>, [global]), string:trim(T) =/= <<>>].

has_token(Name, Token, Headers) ->
    lists:any(fun({N, V}) ->
        N =:= Name andalso lists:member(Token, [string:lowercase(T) || T <- tokens(V)])
    end, Headers).

send_body(Req, _Sock, none, _) -> {ok, Req};
send_body(Req, Sock, _Mode, {buffered, Data}) ->
    case gen_tcp:send(Sock, Data) of
        ok -> {ok, Req};
        {error, Reason} -> {error, Reason, Req}
    end;
send_body(Req, Sock, Mode, stream) -> stream_body(Req, Sock, Mode).

stream_body(Req0, Sock, Mode) ->
    case cowboy_req:read_body(Req0, #{length => ?CHUNK, period => 30000}) of
        {Status, Data, Req1} when Status =:= ok; Status =:= more ->
            Fin = Status =:= ok,
            case write_piece(Sock, Mode, Data, Fin) of
                ok when Fin -> {ok, Req1};
                ok -> stream_body(Req1, Sock, Mode);
                {error, Reason} -> {error, Reason, Req1}
            end
    end.

write_piece(Sock, {length, _}, Data, _Fin) -> gen_tcp:send(Sock, Data);
write_piece(Sock, chunked, Data, Fin) ->
    Size = iolist_size(Data),
    Chunk = case Size of
        0 -> <<>>;
        _ -> [integer_to_binary(Size, 16), <<"\r\n">>, Data, <<"\r\n">>]
    end,
    gen_tcp:send(Sock, case Fin of true -> [Chunk, <<"0\r\n\r\n">>]; false -> Chunk end).

%% ----------------------------------------------------------- the response

%% `{ok, Version, Status, Headers}` (interim 1xx responses skipped) or
%% `{error, Reason}`. Header names are lowercase binaries, in order,
%% repeats kept.
read_head(Sock, Timeout) ->
    _ = inet:setopts(Sock, [{packet, http_bin}, {packet_size, 65536}]),
    Result = read_status(Sock, Timeout),
    _ = inet:setopts(Sock, [{packet, raw}]),
    Result.

read_status(Sock, Timeout) ->
    case gen_tcp:recv(Sock, 0, Timeout) of
        {ok, {http_response, Version, Status, _Reason}} ->
            case read_headers(Sock, Timeout, [], 0) of
                {ok, _} when Status >= 100, Status < 200, Status =/= 101 ->
                    read_status(Sock, Timeout);       % interim response: wait for the real one
                {ok, Headers} -> {ok, Version, Status, Headers};
                {error, _} = E -> E
            end;
        {ok, _} -> {error, bad_response};
        {error, timeout} -> {error, timeout};
        {error, closed} -> {error, closed};
        {error, _} -> {error, bad_response}
    end.

read_headers(_, _, _, N) when N > ?MAX_HEADERS -> {error, bad_response};
read_headers(Sock, Timeout, Acc, N) ->
    case gen_tcp:recv(Sock, 0, Timeout) of
        {ok, {http_header, _, Name, _, Value}} ->
            read_headers(Sock, Timeout, [{header_name(Name), Value} | Acc], N + 1);
        {ok, http_eoh} -> {ok, lists:reverse(Acc)};
        {ok, _} -> {error, bad_response};
        {error, timeout} -> {error, timeout};
        {error, closed} -> {error, closed};
        {error, _} -> {error, bad_response}
    end.

header_name(Name) when is_atom(Name) -> string:lowercase(atom_to_binary(Name));
header_name(Name) -> string:lowercase(Name).

%% How the response body ends (RFC 9112 §6.3).
framing(<<"HEAD">>, _, _) -> none;
framing(_, Status, _) when Status < 200; Status =:= 204; Status =:= 304 -> none;
framing(_, _, Headers) ->
    case lists:keyfind(<<"transfer-encoding">>, 1, Headers) of
        {_, Te} ->
            case lists:last(tokens(string:lowercase(Te))) of
                <<"chunked">> -> chunked;
                _ -> until_close
            end;
        false ->
            case lists:keyfind(<<"content-length">>, 1, Headers) of
                {_, Len} ->
                    try {length, binary_to_integer(string:trim(Len))}
                    catch error:badarg -> until_close
                    end;
                false -> until_close
            end
    end.

%% Sends the status and headers to the client (cowboy picks chunked or
%% length framing for it from what we pass).
start_reply(Req0, Status, Headers, Framing, Ctx) ->
    Drop = ?HOP_BY_HOP ++ connection_tokens_list(Headers),
    Kept = [{N, V} || {N, V} <- Headers, not lists:member(N, Drop)],
    {Cookies, Others} = lists:partition(fun({N, _}) -> N =:= <<"set-cookie">> end, Kept),
    Merged = merge(Others),
    Merged1 = case Framing of
        {length, N} -> Merged#{<<"content-length">> => integer_to_binary(N)};
        none -> Merged;      % a HEAD reply keeps the length the instance gave
        _ -> maps:remove(<<"content-length">>, Merged)
    end,
    Req1 = with_cookies(Req0, [V || {_, V} <- Cookies] ++ maps:get(extra_cookies, Ctx, [])),
    case {Framing, cowboy_req:method(Req0)} of
        %% HEAD: the headers are the whole answer, including the length the
        %% body would have had - which `reply` would overwrite with 0.
        {none, <<"HEAD">>} -> cowboy_req:stream_reply(Status, Merged1, Req1);
        {none, _} -> cowboy_req:reply(Status, Merged1, Req1);
        {{length, 0}, _} -> cowboy_req:reply(Status, Merged1, Req1);
        _ -> cowboy_req:stream_reply(Status, Merged1, Req1)
    end.

connection_tokens_list(Headers) ->
    lists:flatmap(fun({<<"connection">>, V}) -> [string:lowercase(T) || T <- tokens(V)];
                     (_) -> [] end, Headers).

%% Repeats of a header are one comma-separated field (RFC 9110 §5.3).
merge(Pairs) ->
    lists:foldl(fun({N, V}, Acc) ->
        case Acc of
            #{N := Old} -> Acc#{N => [Old, <<", ">>, V]};
            _ -> Acc#{N => V}
        end
    end, #{}, Pairs).

%% Cowboy won't take a `set-cookie` in headers (it builds those from name,
%% value and options); a proxy must pass an instance's through untouched.
%% Its reply code merges the Req's `resp_cookies` values verbatim, one
%% header each - so that's where they go. (cowboy is pinned exactly.)
with_cookies(Req, []) -> Req;
with_cookies(Req, Cookies) ->
    Existing = maps:get(resp_cookies, Req, #{}),
    Raw = maps:from_list([{{raw, I}, C} || {I, C} <- lists:zip(lists:seq(1, length(Cookies)), Cookies)]),
    Req#{resp_cookies => maps:merge(Existing, Raw)}.

finish(#{has_sent_resp := headers} = Req) ->
    cowboy_req:stream_body(<<>>, fin, Req),
    Req#{has_sent_resp => true};
finish(Req) -> Req.

%% -------------------------------------------------------- relaying bodies

%% `{ok, LeftoverBytes}` once the body ended, or `{error, Reason}`.
copy_body(_Sock, _Req, none) -> {ok, <<>>};
copy_body(_Sock, _Req, {length, 0}) -> {ok, <<>>};
copy_body(Sock, Req, {length, N}) -> copy_length(Sock, Req, N);
copy_body(Sock, Req, chunked) -> copy_chunked(Sock, Req, <<>>);
copy_body(Sock, Req, until_close) -> copy_until_close(Sock, Req).

copy_length(_Sock, _Req, 0) -> {ok, <<>>};
copy_length(Sock, Req, N) ->
    case recv(Sock, min(N, ?CHUNK)) of
        {ok, Data} ->
            push(Req, Data),
            copy_length(Sock, Req, N - byte_size(Data));
        {error, Reason} -> {error, Reason}
    end.

copy_until_close(Sock, Req) ->
    case gen_tcp:recv(Sock, 0, edge_proxy_config:get(upstream_timeout_ms)) of
        {ok, Data} -> push(Req, Data), copy_until_close(Sock, Req);
        {error, closed} -> {ok, <<>>};
        {error, Reason} -> {error, Reason}
    end.

%% Chunked framing (RFC 9112 §7.1): hex size line, data, CRLF; a zero-size
%% chunk, trailers, a blank line. Chunk boundaries in what the client gets
%% are cowboy's, not ours.
copy_chunked(Sock, Req, Buf) ->
    case binary:split(Buf, <<"\r\n">>) of
        [Line, Rest] ->
            case chunk_size(Line) of
                {ok, 0} -> trailers(Sock, Rest);
                {ok, Size} -> chunk_data(Sock, Req, Rest, Size);
                error -> {error, bad_chunk}
            end;
        [_] when byte_size(Buf) > 1024 -> {error, bad_chunk};
        [_] ->
            case more(Sock) of
                {ok, Data} -> copy_chunked(Sock, Req, <<Buf/binary, Data/binary>>);
                {error, Reason} -> {error, Reason}
            end
    end.

chunk_data(Sock, Req, Buf, 0) ->
    %% The CRLF that ends the chunk.
    case Buf of
        <<"\r\n", Rest/binary>> -> copy_chunked(Sock, Req, Rest);
        _ when byte_size(Buf) < 2 ->
            case more(Sock) of
                {ok, Data} -> chunk_data(Sock, Req, <<Buf/binary, Data/binary>>, 0);
                {error, Reason} -> {error, Reason}
            end;
        _ -> {error, bad_chunk}
    end;
chunk_data(Sock, Req, <<>>, Left) ->
    case more(Sock) of
        {ok, Data} -> chunk_data(Sock, Req, Data, Left);
        {error, Reason} -> {error, Reason}
    end;
chunk_data(Sock, Req, Buf, Left) ->
    Take = min(Left, byte_size(Buf)),
    <<Part:Take/binary, Rest/binary>> = Buf,
    push(Req, Part),
    chunk_data(Sock, Req, Rest, Left - Take).

%% Trailers are read and dropped. Returns what's left after the final blank
%% line (nothing, from a well-behaved instance).
trailers(Sock, Buf) ->
    case binary:split(Buf, <<"\r\n">>) of
        [<<>>, Rest] -> {ok, Rest};
        [_Trailer, Rest] -> trailers(Sock, Rest);
        [_] when byte_size(Buf) > 8192 -> {error, bad_chunk};
        [_] ->
            case more(Sock) of
                {ok, Data} -> trailers(Sock, <<Buf/binary, Data/binary>>);
                {error, Reason} -> {error, Reason}
            end
    end.

chunk_size(Line) ->
    [Hex | _] = binary:split(Line, <<";">>),
    try {ok, binary_to_integer(string:trim(Hex), 16)}
    catch error:badarg -> error
    end.

more(Sock) -> gen_tcp:recv(Sock, 0, edge_proxy_config:get(upstream_timeout_ms)).
recv(Sock, Len) -> gen_tcp:recv(Sock, Len, edge_proxy_config:get(upstream_timeout_ms)).

%% One piece of the response to the client - after waiting, if the client's
%% connection is behind: cowboy takes data without telling us when it has
%% been written, so the only way to avoid piling up a fast instance's
%% output for a slow client is to look at how much is still queued.
push(#{pid := Pid} = Req, Data) ->
    wait_for_client(Pid, 0),
    cowboy_req:stream_body(Data, nofin, Req).

wait_for_client(Pid, Waited) ->
    case erlang:process_info(Pid, message_queue_len) of
        {_, N} when N > ?MAX_QUEUE, Waited < 60000 ->
            timer:sleep(5),
            wait_for_client(Pid, Waited + 5);
        _ -> ok
    end.

%% ===================================================== protocol upgrades

%% An `Upgrade` request (WebSocket, mostly): a fresh connection, the
%% request sent as it came, and the answer decides:
%%
%%   `{switch, Headers, Socket}`  the instance said 101 - the router hands
%%       the connection to `edge_proxy_splice` with Socket (owned by the
%%       caller) and the instance's headers for the client;
%%   `{ok, Req, Status}`  anything else is an ordinary response, relayed as such;
%%   `{{error, Reason}, Req}`  as for `forward/3`.
tunnel(Req0, #{host := Host, port := Port} = Target, Ctx) ->
    Addr = case inet:parse_address(binary_to_list(Host)) of
        {ok, Ip} -> Ip;
        {error, _} -> binary_to_list(Host)
    end,
    case gen_tcp:connect(Addr, Port, [binary, {active, false}, {packet, raw}, {nodelay, true}],
                         edge_proxy_config:get(upstream_connect_timeout_ms)) of
        {error, Reason} ->
            edge_proxy_health:report_fail(Target),
            {{error, {connect, Reason}}, Req0};
        {ok, Sock} ->
            case request_head(Req0, Ctx, none, tunnel) of
                {error, Reason} -> gen_tcp:close(Sock), {{error, Reason}, Req0};
                Head ->
                    case gen_tcp:send(Sock, Head) of
                        {error, Reason} -> gen_tcp:close(Sock), {{error, {send, Reason}}, Req0};
                        ok -> tunnel_response(Sock, Target, Req0, Ctx)
                    end
            end
    end.

tunnel_response(Sock, Target, Req0, Ctx) ->
    case read_head(Sock, edge_proxy_config:get(upstream_timeout_ms)) of
        {error, Reason} ->
            gen_tcp:close(Sock),
            case node_failure(Reason, new) of
                true -> edge_proxy_health:report_fail(Target);
                false -> ok
            end,
            {{error, Reason}, Req0};
        {ok, _Version, 101, Headers} ->
            edge_proxy_health:report_ok(maps:get(id, Target)),
            %% Whatever the instance sent right after its 101 head stays in
            %% the socket's buffer and is read by the splice.
            {switch, Headers, Sock};
        {ok, _Version, Status, Headers} ->
            edge_proxy_health:report_ok(maps:get(id, Target)),
            Framing = framing(cowboy_req:method(Req0), Status, Headers),
            Req1 = start_reply(Req0, Status, Headers, Framing, Ctx),
            case copy_body(Sock, Req1, Framing) of
                {ok, _} ->
                    gen_tcp:close(Sock),
                    {ok, finish(Req1), Status};
                {error, Reason} ->
                    gen_tcp:close(Sock),
                    exit({shutdown, {upstream_failed, Reason}})
            end
    end.
