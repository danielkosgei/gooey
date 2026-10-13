%% Which target a new request goes to - the one place that decides, kept
%% small and swappable. `pick/3` is the whole contract:
%%
%%   pick(RouteKey, Targets, Ctx) -> {ok, Target} | {error, no_ready}
%%
%% `Targets` is the route's full list, any state. A candidate is a target that
%%
%%   - is `ready` (a `starting` one isn't up yet, a `draining` one takes no new
%%     connections, an `unhealthy` one has been reported down),
%%   - the edge's own breaker still lets traffic go to
%%     (`edge_proxy_health:routable/1`: it has not just failed repeatedly), and
%%   - isn't in `Ctx`'s `exclude` (targets this request already failed on).
%%
%% `Ctx` also carries what a policy may use (`pin`: the target the client's
%% affinity cookie names).
%%
%% The policy is the module in `persistent_term` `edge_proxy_selector`
%% (default: this one), so a different one - least-connections, say - can be
%% swapped in without touching the request path. Today's: honour a valid pin,
%% otherwise round-robin over the candidates - with a target that has just
%% (re)joined taking only a growing share (slow start), so a node that is
%% back doesn't get the whole herd at once.
-module(edge_proxy_select).

-export([pick/3, ready/1, candidates/2, selector/0, weight/1]).

-define(ROUND_ROBIN, edge_proxy_rr).
%% A rejoining target's share never starts below this.
-define(MIN_WEIGHT, 0.05).

%% The configured policy's pick - what the request path calls.
selector() ->
    persistent_term:get(edge_proxy_selector, ?MODULE).

ready(Targets) ->
    [T || #{state := ready} = T <- Targets].

%% The targets that may take a new request.
candidates(Targets, Excluded) ->
    [T || #{state := ready, id := Id} = T <- Targets,
          not lists:member(Id, Excluded),
          edge_proxy_health:routable(Id)].

pick(Key, Targets, Ctx) ->
    case candidates(Targets, maps:get(exclude, Ctx, [])) of
        [] -> {error, no_ready};
        Candidates ->
            case pinned(Candidates, maps:get(pin, Ctx, undefined)) of
                {ok, Target} -> {ok, Target};
                error -> {ok, round_robin(Key, slow_start(Candidates))}
            end
    end.

pinned(_Candidates, undefined) -> error;
pinned(Candidates, Id) ->
    case [T || #{id := I} = T <- Candidates, I =:= Id] of
        [T | _] -> {ok, T};
        [] -> error
    end.

%% Each target is in with probability `weight/1`; if that leaves none, all of
%% them are.
slow_start(Candidates) ->
    case [T || #{id := Id} = T <- Candidates, rand:uniform() =< weight(Id)] of
        [] -> Candidates;
        Eligible -> Eligible
    end.

%% 1.0 for a target that has been in rotation a while; a growing fraction
%% for one that rejoined within `slow_start_ms`.
weight(Id) ->
    Ramp = edge_proxy_config:get(slow_start_ms),
    case edge_proxy_health:rejoined_at(Id) of
        undefined -> 1.0;
        _ when Ramp =< 0 -> 1.0;
        Since ->
            Elapsed = erlang:monotonic_time(millisecond) - Since,
            case Elapsed >= Ramp of
                true -> 1.0;
                false -> max(?MIN_WEIGHT, Elapsed / Ramp)
            end
    end.

%% A counter per route, bumped atomically: concurrent requests get
%% consecutive turns without any process in the way. The list order is the
%% control plane's (stable), so the rotation is even.
round_robin(Key, Candidates) ->
    N = ets:update_counter(?ROUND_ROBIN, Key, 1, {Key, 0}),
    lists:nth(N rem length(Candidates) + 1, Candidates).
