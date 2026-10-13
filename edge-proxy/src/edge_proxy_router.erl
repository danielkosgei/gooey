%% The request path, as a cowboy middleware (docs/edge-routing.md §Requests):
%%
%%   host    the Host (or :authority), normalised; must be one the TLS
%%           connection's certificate speaks for
%%   app     host -> route, from the routing table (ETS - nothing else is
%%           consulted per request: no process, no control-plane call)
%%   target  the route's ready targets -> one, by `edge_proxy_select`
%%           (a valid affinity cookie first)
%%   send    `edge_proxy_upstream:forward/3`, or `tunnel/3` for an upgrade
%%
%% What the client sees when it can't be served:
%%   400  no usable Host
%%   421  the connection's certificate doesn't cover that host
%%   404  no app has that host
%%   503  the app has no ready target (Retry-After says when to ask again)
%%   502  the instance refused or dropped the connection or its answer
%%   504  the instance didn't answer in time
%% Bodies say nothing about addresses, instances or the mesh.
-module(edge_proxy_router).
-behaviour(cowboy_middleware).

-export([execute/2]).

execute(Req0, Env) ->
    ReqId = request_id(),
    Req = cowboy_req:set_resp_header(<<"x-request-id">>, ReqId, Req0),
    case edge_proxy_table:normalize_host(cowboy_req:host(Req)) of
        error -> error_reply(400, <<"Bad Request: no usable Host\n">>, Req);
        {ok, Host} ->
            case guard(maps:get(sni, Env, undefined), Host) of
                misdirected ->
                    error_reply(421, <<"Misdirected Request: this connection is not for that host\n">>, Req);
                ok -> route(Req, Env, Host, ReqId)
            end
    end.

%% A connection is for the names its certificate covers (RFC 9110 §7.4):
%% the one that was asked for in the handshake, and - since a wildcard
%% certificate covers many - any other that the same certificate serves.
%% No certificate for the SNI name (so the default one was presented), or a
%% Host that needs a different certificate: misdirected, and nothing is
%% forwarded.
guard(Sni, Host) ->
    case edge_proxy_store:cert_key(Sni) of
        error -> misdirected;
        {ok, Key} ->
            case edge_proxy_store:cert_key(Host) of
                {ok, Key} -> ok;
                _ -> misdirected
            end
    end.

route(Req0, Env, Host, ReqId) ->
    case edge_proxy_table:lookup(Host) of
        {error, unknown_host} ->
            error_reply(404, <<"Not Found: no app is served at this address\n">>, Req0);
        {ok, Key, Targets} ->
            edge_proxy_health:note_request(),
            Ready = edge_proxy_select:ready(Targets),
            Pin = edge_proxy_affinity:pin(cookies(Req0), Key, Ready),
            {Body, Req} = prepare_body(Req0),
            Ctx = (request_ctx(Req, Host, ReqId))#{body => Body, pin => Pin},
            case pick(Key, Targets, Ctx, []) of
                {error, no_ready} ->
                    Retry = integer_to_binary(edge_proxy_config:get(retry_after_seconds)),
                    error_reply(503, [{<<"retry-after">>, Retry}],
                                <<"Service Unavailable: no instance is ready to take this request\n">>, Req);
                {ok, Target} ->
                    attempt(Req, Env, Key, Targets, Target, Ctx, [], 1)
            end
    end.

pick(Key, Targets, Ctx, Tried) ->
    (edge_proxy_select:selector()):pick(Key, Targets, Ctx#{exclude => Tried}).

%% One attempt at one target - and, if it fails before anything was sent to the
%% client, perhaps another at a different one (docs/edge-failover.md):
%%
%%   - a failure to *connect* means nothing reached the instance, so any
%%     request that can be sent again may go to another;
%%   - a failure after the request was sent (it was reset, closed, or never
%%     answered) may have been acted on, so only a request that is safe to
%%     repeat - GET, HEAD, OPTIONS, or one carrying an `Idempotency-Key` - may;
%%   - either way the body must be replayable (none, or small enough to have
%%     been read first), the request must have tries left, another candidate
%%     must exist, and the retry budget must allow it (it exists so a failing
%%     node can't multiply the load on the others).
%% Otherwise the client is told: 502 / 504 with a body that says it was not
%% retried, or 503 when nothing healthy is left.
attempt(Req, Env, {AppId, _} = Key, Targets, #{id := TargetId} = Target, Ctx, Tried, Attempt) ->
    Result = case is_upgrade(Req) of
        true -> edge_proxy_upstream:tunnel(Req, Target, Ctx);
        false -> edge_proxy_upstream:forward(Req, Target, Ctx#{target => Target})
    end,
    case Result of
        {ok, Req1, Status} ->
            edge_proxy_metrics:inc({requests, AppId, TargetId, class(Status)}),
            {stop, Req1};
        {switch, UpHeaders, UpSock} ->
            edge_proxy_metrics:inc({requests, AppId, TargetId, <<"1xx">>}),
            {ok, switch(Req, Key, TargetId, UpHeaders, UpSock), Env};
        {{error, Reason}, Req1} ->
            edge_proxy_metrics:inc({upstream_failure, failure_name(Reason)}),
            Tried1 = [TargetId | Tried],
            case retry_target(Req1, Key, Targets, Ctx, Reason, Tried1, Attempt) of
                {retry, Next} ->
                    edge_proxy_metrics:inc({retry, failure_name(Reason)}),
                    attempt(Req1, Env, Key, Targets, Next, Ctx, Tried1, Attempt + 1);
                {give_up, Why} ->
                    failed(Reason, Why, Req1)
            end
    end.

%% Whether (and where) to retry: `{retry, Target}` or `{give_up, Why}`.
retry_target(Req, Key, Targets, Ctx, Reason, Tried, Attempt) ->
    %% A body that was buffered (or none) can be sent again. A streamed one
    %% can't - unless nothing was read from the client yet, which is the case
    %% when the connection to the instance could not even be made.
    Replayable = maps:get(body, Ctx) =/= stream orelse connect_failure(Reason),
    case Attempt < edge_proxy_config:get(max_attempts) of
        false -> {give_up, no_tries_left};
        true when not Replayable -> {give_up, not_replayable};
        true ->
            case safe_to_repeat(Reason, Req) of
                false -> {give_up, not_safe};
                true ->
                    case pick(Key, Targets, Ctx, Tried) of
                        {error, no_ready} -> {give_up, no_alternative};
                        {ok, Next} when Reason =:= aborted ->
                            %% Moving what was in flight off a target the edge
                            %% itself has just taken out of rotation: bounded
                            %% by what was in flight - one retry each, never a
                            %% storm - so it doesn't spend the budget.
                            {retry, Next};
                        {ok, Next} ->
                            case edge_proxy_health:allow_retry() of
                                true -> {retry, Next};
                                false ->
                                    edge_proxy_metrics:inc(retry_budget_exhausted),
                                    {give_up, budget}
                            end
                    end
            end
    end.

connect_failure({connect, _}) -> true;
connect_failure(_) -> false.

%% Did the request possibly reach the instance? If not (the connection was
%% never made) it can go anywhere; if it may have, only if repeating it is safe.
safe_to_repeat({connect, _}, _Req) -> true;
safe_to_repeat(Reason, _Req) when Reason =:= bad_request; Reason =:= bad_response -> false;
safe_to_repeat(_, Req) ->
    idempotent(cowboy_req:method(Req)) orelse cowboy_req:header(<<"idempotency-key">>, Req) =/= undefined.

idempotent(<<"GET">>) -> true;
idempotent(<<"HEAD">>) -> true;
idempotent(<<"OPTIONS">>) -> true;
idempotent(_) -> false.

%% Small bodies are read before the request is sent, so that it can be sent
%% again if the instance fails; bigger ones, and ones of unknown length, are
%% streamed (and so can't be).
prepare_body(Req) ->
    case cowboy_req:has_body(Req) of
        false -> {none, Req};
        true ->
            Limit = edge_proxy_config:get(body_buffer_limit),
            case cowboy_req:body_length(Req) of
                N when is_integer(N), N =< Limit -> read_all(Req, <<>>);
                _ -> {stream, Req}
            end
    end.

read_all(Req0, Acc) ->
    case cowboy_req:read_body(Req0, #{length => 65536, period => 5000}) of
        {ok, Data, Req} -> {{buffered, <<Acc/binary, Data/binary>>}, Req};
        {more, Data, Req} -> read_all(Req, <<Acc/binary, Data/binary>>)
    end.

failure_name({connect, _}) -> connect;
failure_name({send, _}) -> send;
failure_name(Reason) when is_atom(Reason) -> Reason;
failure_name(_) -> other.

%% The instance said 101: the client gets its headers (plus a cookie pinning
%% reconnects to this target, for WebSockets), and the connection is spliced.
switch(Req, Key, TargetId, UpHeaders, UpSock) ->
    Headers = maps:from_list(headers_for_client(UpHeaders, Key, TargetId, Req)),
    ok = edge_proxy_splice:start(Req, Headers, UpSock, Key, TargetId),
    Req.

headers_for_client(UpHeaders, Key, TargetId, Req) ->
    {Cookies, Others} = lists:partition(fun({N, _}) -> N =:= <<"set-cookie">> end, UpHeaders),
    Pinned = case websocket(Req) of
        true -> [iolist_to_binary(edge_proxy_affinity:set_cookie(Key, TargetId, #{}))];
        false -> []
    end,
    [{<<"x-request-id">>, cowboy_req:resp_header(<<"x-request-id">>, Req)}
     | [{N, V} || {N, V} <- Others, N =/= <<"x-request-id">>]]
    ++ case [V || {_, V} <- Cookies] ++ Pinned of
           [] -> [];
           All -> [{<<"set-cookie">>, All}]
       end.

failed(bad_request, _, Req) -> error_reply(400, <<"Bad Request\n">>, Req);
failed(timeout, Why, Req) -> error_reply(504, <<"Gateway Timeout", (note(Why))/binary>>, Req);
failed(_, Why, Req) -> error_reply(502, <<"Bad Gateway", (note(Why))/binary>>, Req).

%% Says why the request wasn't tried again - without saying where it went.
note(not_safe) ->
    <<": the instance failed after the request was sent, and repeating a request"
      " that is not idempotent could do its work twice, so it was not retried\n">>;
note(not_replayable) ->
    <<": the instance failed, and the request body was streamed so it can't be sent again\n">>;
note(budget) -> <<": the instance failed, and the retry budget is spent\n">>;
note(_) -> <<"\n">>.

%% ---------------------------------------------------------------- helpers

request_ctx(Req, Host, ReqId) ->
    {Ip, _} = cowboy_req:peer(Req),
    #{request_id => ReqId,
      client_ip => list_to_binary(inet:ntoa(Ip)),
      host => Host,
      host_header => host_header(Req)}.

%% The Host the client sent, port and all - the instance may care.
host_header(Req) ->
    case cowboy_req:header(<<"host">>, Req) of
        undefined ->
            Host = cowboy_req:host(Req),
            case cowboy_req:port(Req) of
                443 -> Host;
                Port -> iolist_to_binary([Host, $:, integer_to_binary(Port)])
            end;
        Value -> Value
    end.

cookies(Req) ->
    try cowboy_req:parse_cookies(Req)
    catch _:_ -> []     % a malformed Cookie header only costs the client its pin
    end.

%% An Upgrade request on HTTP/1.1 (HTTP/2 has no such thing).
is_upgrade(#{version := 'HTTP/1.1'} = Req) ->
    cowboy_req:header(<<"upgrade">>, Req) =/= undefined
        andalso lists:member(<<"upgrade">>, connection_tokens(Req));
is_upgrade(_) -> false.

websocket(Req) ->
    case cowboy_req:header(<<"upgrade">>, Req) of
        undefined -> false;
        V -> string:lowercase(V) =:= <<"websocket">>
    end.

connection_tokens(Req) ->
    case cowboy_req:header(<<"connection">>, Req) of
        undefined -> [];
        V -> [string:lowercase(string:trim(T)) || T <- binary:split(V, <<",">>, [global])]
    end.

class(Status) when is_integer(Status), Status >= 100 ->
    list_to_binary([integer_to_list(Status div 100), "xx"]);
class(_) -> <<"unknown">>.

request_id() ->
    binary:encode_hex(crypto:strong_rand_bytes(8), lowercase).

error_reply(Status, Body, Req) -> error_reply(Status, [], Body, Req).

error_reply(Status, Headers, Body, Req0) ->
    edge_proxy_metrics:inc({error, Status}),
    Req = cowboy_req:reply(Status, maps:from_list([{<<"content-type">>, <<"text/plain; charset=utf-8">>}
                                                    | Headers]), Body, Req0),
    {stop, Req}.
