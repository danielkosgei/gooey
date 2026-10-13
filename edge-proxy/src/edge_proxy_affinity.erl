%% Reconnect affinity: a client whose WebSocket (or other long-lived
%% connection) landed on one target is sent back to it while it's ready.
%%
%% A `gooey_affinity` cookie, set when a connection is upgraded, names the
%% target - without containing anything about it. The value is a keyed
%% hash (HMAC-SHA256 under the edge's secret) of the route and target id:
%% the edge checks a request's cookie by computing the value for each ready
%% target of the route and comparing. So the cookie reveals no internal id
%% or address, and cannot be forged or aimed at a target of another
%% route. A pin to a target that isn't ready (or no longer exists) simply
%% matches nothing, and the request is routed like any other.
%%
%% The secret is `GOOEY_EDGE_AFFINITY_SECRET`, shared by all edges so a
%% cookie works on whichever edge a reconnect lands on; if it isn't set, a
%% random one is made at boot (affinity then only holds within one edge).
-module(edge_proxy_affinity).

-export([cookie_name/0, set_secret/1, random_secret/0, token/3, pin/3, set_cookie/3]).

-define(COOKIE, <<"gooey_affinity">>).
-define(MAX_AGE, 86400).

cookie_name() -> ?COOKIE.

set_secret(Secret) when byte_size(Secret) >= 16 ->
    persistent_term:put(edge_proxy_affinity_secret, Secret).

random_secret() -> crypto:strong_rand_bytes(32).

secret() ->
    persistent_term:get(edge_proxy_affinity_secret).

%% The cookie value that pins a client of `RouteKey` to `TargetId`.
token({AppId, Port}, TargetId, Secret) ->
    Mac = crypto:mac(hmac, sha256, Secret,
                     [<<"affinity|">>, AppId, <<"|">>, integer_to_binary(Port),
                      <<"|">>, TargetId]),
    base64:encode(binary:part(Mac, 0, 18), #{mode => urlsafe, padding => false}).

%% The id of the ready target a request's cookies pin it to, if any.
%% `Cookies` is the parsed list (`cowboy_req:parse_cookies/1`).
pin(Cookies, RouteKey, Ready) ->
    case [V || {N, V} <- Cookies, N =:= ?COOKIE] of
        [] -> undefined;
        Values ->
            Secret = secret(),
            Match = [Id || #{id := Id} <- Ready,
                           lists:any(fun(V) -> equal(V, token(RouteKey, Id, Secret)) end, Values)],
            case Match of
                [Id | _] -> Id;
                [] -> undefined
            end
    end.

%% The `Set-Cookie` value pinning a client to `TargetId`.
set_cookie(RouteKey, TargetId, _Opts) ->
    [?COOKIE, <<"=">>, token(RouteKey, TargetId, secret()),
     <<"; Path=/; Max-Age=">>, integer_to_binary(?MAX_AGE),
     <<"; Secure; HttpOnly; SameSite=Lax">>].

%% Constant-time comparison: a mismatch must not reveal how much matched.
equal(A, B) when byte_size(A) =:= byte_size(B) ->
    crypto:hash_equals(A, B);
equal(_, _) ->
    false.
