%% The routing table (docs/edge-routing.md): which targets serve a host.
%%
%%   host        -> route key {AppId, Port}            (edge_proxy_hosts)
%%   route key   -> {Version, [Target]}                (edge_proxy_groups)
%%
%% It lives in ETS (owned by `edge_proxy_store`), so the request path reads
%% it without a message to any process, and without ever asking the control
%% plane: the control plane pushes changes (`edge_proxy_control`), this
%% module applies them.
%%
%% A target is a map:
%%
%%   #{id, node, host, port, state, release, drain_since}
%%
%% `state` is `starting` (booting, no traffic yet), `ready` (takes new
%% connections), or `draining` (existing connections only). A target that
%% is gone from an update is removed.
%%
%% Updates are idempotent and versioned. The control plane sends a group's
%% *whole* target list with a per-group sequence number; an update whose
%% sequence isn't newer than what is stored (a duplicate, or one that
%% arrived late) changes nothing. Adding, readying, draining and removing
%% a target are not separate events that could be lost: they are the
%% difference between two consecutive lists, which this module computes
%% (`transitions/0`), and which the periodic full resync repairs if a
%% whole update went missing.
-module(edge_proxy_table).

-export([normalize_host/1, lookup/1, group/1,
         replace/3, apply_group/5, remove_group/4, apply_hosts/4,
         drop_target/2, epoch/0, hosts_version/0, groups/0, host_count/0,
         synced_at/0]).

-type version() :: {integer(), non_neg_integer()}.
-type target() :: #{id := binary(), node := binary(), host := binary(),
                    port := inet:port_number(), state := starting | ready | draining,
                    release := integer(), drain_since => integer()}.
%% A transition is `{RouteKey, Change}` with `Change` one of:
-type change() :: {added, target()}
                    | {state, From :: atom(), target()}
                    | {updated, target()}
                    | {removed, target()}.
-type transition() :: {{binary(), inet:port_number()}, change()}.
-export_type([target/0, change/0, transition/0, version/0]).

-define(HOSTS, edge_proxy_hosts).
-define(GROUPS, edge_proxy_groups).
-define(META, edge_proxy_meta).

%% ----------------------------------------------------------- host names

%% The name a request is for: lowercase, without a port or a trailing dot.
%% `error` for anything that can't be a DNS name (an IP literal, an empty
%% host, characters a host never has) - those match no app.
normalize_host(Host) when is_binary(Host) ->
    Lower = string:lowercase(string:trim(Host)),
    NoPort = case binary:split(Lower, <<":">>) of
        [Name, Port] ->
            case lists:all(fun(C) -> C >= $0 andalso C =< $9 end, binary_to_list(Port))
                 andalso Port =/= <<>> of
                true -> Name;
                false -> invalid
            end;
        [Name] -> Name;
        _ -> invalid
    end,
    case NoPort of
        invalid -> error;
        _ ->
            Name1 = string:trim(NoPort, trailing, "."),
            valid(Name1)
    end;
normalize_host(_) ->
    error.

valid(<<>>) -> error;
valid(Name) when byte_size(Name) > 253 -> error;
valid(Name) ->
    Ok = lists:all(fun(C) ->
        (C >= $a andalso C =< $z) orelse (C >= $0 andalso C =< $9)
            orelse C =:= $- orelse C =:= $. orelse C =:= $_
    end, binary_to_list(Name)),
    Labels = binary:split(Name, <<".">>, [global]),
    case Ok andalso lists:all(fun(L) -> L =/= <<>> end, Labels) andalso not is_ip(Name) of
        true -> {ok, Name};
        false -> error
    end.

is_ip(Name) ->
    case inet:parse_address(binary_to_list(Name)) of
        {ok, _} -> true;
        {error, _} -> false
    end.

%% -------------------------------------------------------------- reading

%% The request path's whole lookup: `{ok, RouteKey, Targets}` or
%% `{error, unknown_host}`.
lookup(Host) ->
    case ets:lookup(?HOSTS, Host) of
        [{_, Key}] ->
            case ets:lookup(?GROUPS, Key) of
                [{_, _Version, Targets}] -> {ok, Key, Targets};
                [] -> {ok, Key, []}
            end;
        [] -> {error, unknown_host}
    end.

group(Key) ->
    case ets:lookup(?GROUPS, Key) of
        [{_, Version, Targets}] -> {ok, Version, Targets};
        [] -> {error, not_found}
    end.

groups() -> [{K, V, T} || {K, V, T} <- ets:tab2list(?GROUPS)].
host_count() -> ets:info(?HOSTS, size).

epoch() ->
    case ets:lookup(?META, routes_epoch) of [{_, E}] -> E; [] -> undefined end.

hosts_version() ->
    case ets:lookup(?META, hosts_version) of [{_, V}] -> V; [] -> undefined end.

%% Milliseconds (monotonic) when a routing update was last applied or
%% confirmed by a full resync; `undefined` before the first.
synced_at() ->
    case ets:lookup(?META, routes_synced_at) of [{_, T}] -> T; [] -> undefined end.

%% -------------------------------------------------------------- writing

%% A full snapshot: this, exactly, replacing whatever was there. The
%% control plane sends one on subscribing and on every resync; it is also
%% what starts a new epoch (a control-plane restart), so nothing from an
%% older one can apply after it.
%%
%% Hosts: `[{Host, AppId, Port}]`. Groups: `[{AppId, Port, Seq, [WireTarget]}]`.
%% Returns the transitions the replacement amounted to.
replace(Epoch, Hosts, Groups) ->
    Old = maps:from_list([{K, T} || {K, _, T} <- ets:tab2list(?GROUPS)]),
    New = [{{AppId, Port}, Seq, Targets} || {AppId, Port, Seq, Targets} <- Groups],
    Transitions = lists:flatmap(fun({Key, Seq, Wire}) ->
        Existing = maps:get(Key, Old, []),
        Merged = merge(Existing, Wire),
        ets:insert(?GROUPS, {Key, {Epoch, Seq}, Merged}),
        [{Key, Tr} || Tr <- transitions(Existing, Merged)]
    end, New),
    Kept = [Key || {Key, _, _} <- New],
    Gone = [{Key, {removed, T}} || {Key, Ts} <- maps:to_list(Old),
                                   not lists:member(Key, Kept), T <- Ts],
    [ets:delete(?GROUPS, Key) || Key <- maps:keys(Old), not lists:member(Key, Kept)],
    %% New entries first - one insert, atomic to readers - then only the
    %% hosts that are gone. Clearing the table and refilling it would leave a
    %% moment in which every host is unknown (a 404 for any request that
    %% looked in it), on every periodic resync.
    NewHosts = [{Host, {AppId, Port}} || {Host, AppId, Port} <- Hosts],
    ets:insert(?HOSTS, NewHosts),
    Current = maps:from_list(NewHosts),
    [ets:delete(?HOSTS, Host) || {Host, _} <- ets:tab2list(?HOSTS), not maps:is_key(Host, Current)],
    ets:insert(?META, [{routes_epoch, Epoch}, {hosts_version, {Epoch, 0}}, {routes_synced_at, now_ms()}]),
    Transitions ++ Gone.

%% One group's whole target list, version `{Epoch, Seq}`: `{applied,
%% Transitions}`, or `{stale, []}` if
%% it isn't newer than what the table has (or is from another epoch).
apply_group(Epoch, AppId, Port, Seq, Wire) ->
    Key = {AppId, Port},
    case epoch() of
        Epoch ->
            Existing = case ets:lookup(?GROUPS, Key) of
                [{_, {_, OldSeq}, Ts}] when Seq =< OldSeq -> {stale, Ts};
                [{_, _, Ts}] -> {fresh, Ts};
                [] -> {fresh, []}
            end,
            case Existing of
                {stale, _} -> {stale, []};
                {fresh, Old} ->
                    Merged = merge(Old, Wire),
                    ets:insert(?GROUPS, {Key, {Epoch, Seq}, Merged}),
                    touch(),
                    {applied, [{Key, C} || C <- transitions(Old, Merged)]}
            end;
        _ -> {stale, []}
    end.

remove_group(Epoch, AppId, Port, Seq) ->
    Key = {AppId, Port},
    case {epoch(), ets:lookup(?GROUPS, Key)} of
        {Epoch, [{_, {_, OldSeq}, Old}]} when Seq > OldSeq ->
            ets:delete(?GROUPS, Key),
            touch(),
            {applied, [{Key, {removed, T}} || T <- Old]};
        _ -> {stale, []}
    end.

%% Host additions and removals, version `{Epoch, Seq}` of the hosts stream.
apply_hosts(Epoch, Seq, Added, Removed) ->
    case {epoch(), hosts_version()} of
        {Epoch, {Epoch, Current}} when Seq > Current ->
            [ets:delete(?HOSTS, H) || H <- Removed],
            ets:insert(?HOSTS, [{H, {AppId, Port}} || {H, AppId, Port} <- Added]),
            ets:insert(?META, {hosts_version, {Epoch, Seq}}),
            touch(),
            applied;
        _ -> stale
    end.

%% Forgets one target locally (the edge finished draining it). The control
%% plane may keep listing it as draining; a draining target we don't know
%% is ignored, so it doesn't come back.
drop_target(Key, TargetId) ->
    case ets:lookup(?GROUPS, Key) of
        [{_, V, Ts}] ->
            {Gone, Kept} = lists:partition(fun(#{id := Id}) -> Id =:= TargetId end, Ts),
            ets:insert(?GROUPS, {Key, V, Kept}),
            [{Key, {removed, T}} || T <- Gone];
        [] -> []
    end.

touch() -> ets:insert(?META, {routes_synced_at, now_ms()}).
now_ms() -> erlang:monotonic_time(millisecond).

%% ------------------------------------------------------------- the diff

%% The new list, from the wire's, with what only this edge knows kept:
%% when a target started draining here. A draining target the edge doesn't
%% already have is dropped - there's nothing to drain, and it is not
%% something to route to.
merge(Old, Wire) ->
    Known = maps:from_list([{Id, T} || #{id := Id} = T <- Old]),
    lists:filtermap(fun(W) ->
        T = from_wire(W),
        #{id := Id, state := State} = T,
        case {State, maps:find(Id, Known)} of
            {draining, error} -> false;
            {draining, {ok, #{state := draining} = Was}} ->
                {true, T#{drain_since => maps:get(drain_since, Was, now_ms())}};
            {draining, {ok, _}} -> {true, T#{drain_since => now_ms()}};
            _ -> {true, T}
        end
    end, Wire).

from_wire({target, Id, Node, Host, Port, State, Release}) ->
    #{id => Id, node => Node, host => Host, port => Port, state => State, release => Release}.

%% What changed, as the events the brief names: added, ready/draining (a
%% state change), removed - plus `updated` for a target whose release (a
%% hot upgrade) or address changed while it kept serving.
transitions(Old, New) ->
    OldById = maps:from_list([{Id, T} || #{id := Id} = T <- Old]),
    NewById = maps:from_list([{Id, T} || #{id := Id} = T <- New]),
    Added = [{added, T} || #{id := Id} = T <- New, not maps:is_key(Id, OldById)],
    Changed = lists:flatmap(fun(#{id := Id, state := S} = T) ->
        case maps:find(Id, OldById) of
            error -> [];
            {ok, #{state := S} = Was} ->
                case essentially_equal(Was, T) of
                    true -> [];
                    false -> [{updated, T}]
                end;
            {ok, #{state := From}} -> [{state, From, T}]
        end
    end, New),
    Removed = [{removed, T} || #{id := Id} = T <- Old, not maps:is_key(Id, NewById)],
    Added ++ Changed ++ Removed.

essentially_equal(A, B) ->
    maps:without([drain_since], A) =:= maps:without([drain_since], B).
