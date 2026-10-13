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

route(Req, Env, Host, ReqId) ->
    case edge_proxy_table:lookup(Host) of
        {error, unknown_host} ->
            error_reply(404, <<"Not Found: no app is served at this address\n">>, Req);
        {ok, Key, Targets} ->
            Ready = edge_proxy_select:ready(Targets),
            Pin = edge_proxy_affinity:pin(cookies(Req), Key, Ready),
            Ctx0 = #{pin => Pin, host => Host, request_id => ReqId},
            Selector = edge_proxy_select:selector(),
            case Selector:pick(Key, Targets, Ctx0) of
                {error, no_ready} ->
                    Retry = integer_to_binary(edge_proxy_config:get(retry_after_seconds)),
                    error_reply(503, [{<<"retry-after">>, Retry}],
                                <<"Service Unavailable: the app is starting or being replaced\n">>, Req);
                {ok, Target} ->
                    send(Req, Env, Key, Target, request_ctx(Req, Host, ReqId))
            end
    end.

send(Req, Env, {AppId, _} = Key, #{id := TargetId} = Target, Ctx) ->
    Upgrade = is_upgrade(Req),
    case case Upgrade of
        true -> edge_proxy_upstream:tunnel(Req, Target, Ctx);
        false -> edge_proxy_upstream:forward(Req, Target, Ctx)
    end of
        {ok, Req1, Status} ->
            edge_proxy_metrics:inc({requests, AppId, TargetId, class(Status)}),
            {stop, Req1};
        {switch, UpHeaders, UpSock} ->
            edge_proxy_metrics:inc({requests, AppId, TargetId, <<"1xx">>}),
            {ok, switch(Req, Key, TargetId, UpHeaders, UpSock), Env};
        {{error, Reason}, Req1} ->
            failed(Reason, Req1)
    end.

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

failed(bad_request, Req) -> error_reply(400, <<"Bad Request\n">>, Req);
failed(timeout, Req) -> error_reply(504, <<"Gateway Timeout\n">>, Req);
failed(_, Req) -> error_reply(502, <<"Bad Gateway\n">>, Req).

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
