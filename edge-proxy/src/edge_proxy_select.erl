%% Which target a new request goes to - the one place that decides, kept
%% small and swappable. `pick/3` is the whole contract:
%%
%%   pick(RouteKey, Targets, Ctx) -> {ok, Target} | {error, no_ready}
%%
%% `Targets` is the route's full list, any state. Only `ready` ones are
%% candidates: a `starting` target isn't up yet and a `draining` one takes
%% no new connections. `Ctx` carries what a policy may use (`pin`: the
%% target the client's affinity cookie names).
%%
%% The policy is the module in `persistent_term` `edge_proxy_selector`
%% (default: this one), so the health-aware failover work can bring its own
%% - one that ejects failing targets, or is asked again after a failed
%% attempt - without touching the request path. Today's policy: honour a
%% valid pin, otherwise round-robin over the ready targets.
-module(edge_proxy_select).

-export([pick/3, ready/1, selector/0]).

-define(ROUND_ROBIN, edge_proxy_rr).

%% The configured policy's pick - what the request path calls.
selector() ->
    persistent_term:get(edge_proxy_selector, ?MODULE).

ready(Targets) ->
    [T || #{state := ready} = T <- Targets].

pick(Key, Targets, Ctx) ->
    case ready(Targets) of
        [] -> {error, no_ready};
        Ready ->
            case pinned(Ready, maps:get(pin, Ctx, undefined)) of
                {ok, Target} -> {ok, Target};
                error -> {ok, round_robin(Key, Ready)}
            end
    end.

pinned(_Ready, undefined) -> error;
pinned(Ready, Id) ->
    case [T || #{id := I} = T <- Ready, I =:= Id] of
        [T | _] -> {ok, T};
        [] -> error
    end.

%% A counter per route, bumped atomically: concurrent requests get
%% consecutive turns without any process in the way. The list order is the
%% control plane's (stable), so the rotation is even.
round_robin(Key, Ready) ->
    N = ets:update_counter(?ROUND_ROBIN, Key, 1, {Key, 0}),
    lists:nth(N rem length(Ready) + 1, Ready).
