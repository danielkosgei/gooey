%% ACME HTTP-01 answers the HTTP listener serves: from the cache the
%% control plane fills, else by asking its gateway (which reads the shared
%% store every edge answers from) - the CA may validate through any edge,
%% including one that hasn't been told yet.
-module(edge_proxy_acme).

-export([challenge/1]).

-define(ASK_TIMEOUT_MS, 3000).

challenge(Token) ->
    case edge_proxy_store:challenge(Token) of
        {ok, KeyAuth} -> {ok, KeyAuth};
        {error, nil} ->
            case edge_proxy_store:gateway() of
                {error, nil} -> {error, nil};
                {ok, Gateway} ->
                    Ref = make_ref(),
                    Gateway ! {gooey_edge, challenge, self(), Ref, Token},
                    receive
                        {gooey_edge_challenge_reply, Ref, {ok, KeyAuth}} -> {ok, KeyAuth};
                        {gooey_edge_challenge_reply, Ref, _} -> {error, nil}
                    after ?ASK_TIMEOUT_MS -> {error, nil}
                    end
            end
    end.
