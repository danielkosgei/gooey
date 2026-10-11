%% Where a host's requests go, and HTTP-01 answers the push hasn't
%% delivered yet: asked of the control-plane gateway, routes cached
%% briefly so a busy host costs one lookup per TTL rather than one per
%% connection.
-module(edge_proxy_routes).

-export([lookup/2, challenge/1]).

-define(ASK_TIMEOUT_MS, 3000).

%% `{ok, {Host, Port}}`, `{error, unknown}` (no app serves it) or
%% `{error, unavailable}` (no gateway to ask).
lookup(Host, TtlMs) ->
    case edge_proxy_store:cached_route(Host) of
        {ok, Upstream} -> {ok, Upstream};
        {error, nil} ->
            case ask(route, Host, gooey_edge_route) of
                {ok, {ok, Upstream}} ->
                    edge_proxy_store:cache_route(Host, Upstream, TtlMs),
                    {ok, Upstream};
                {ok, {error, _}} -> {error, unknown};
                {error, _} -> {error, unavailable}
            end
    end.

%% The key authorization for `Token`: the cache, else the gateway (which
%% reads the shared store every edge node answers from).
challenge(Token) ->
    case edge_proxy_store:challenge(Token) of
        {ok, KeyAuth} -> {ok, KeyAuth};
        {error, nil} ->
            case ask(challenge, Token, gooey_edge_challenge_reply) of
                {ok, {ok, KeyAuth}} -> {ok, KeyAuth};
                _ -> {error, nil}
            end
    end.

ask(What, Subject, ReplyTag) ->
    case edge_proxy_store:gateway() of
        {error, nil} -> {error, no_gateway};
        {ok, Gateway} ->
            Ref = make_ref(),
            Gateway ! {gooey_edge, What, self(), Ref, Subject},
            receive
                {ReplyTag, Ref, Result} -> {ok, Result}
            after ?ASK_TIMEOUT_MS ->
                {error, timeout}
            end
    end.
