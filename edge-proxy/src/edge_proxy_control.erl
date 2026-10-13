%% The edge's subscription to the control plane (docs/edge-tls.md §Edges,
%% docs/edge-routing.md §Keeping the table current): subscribes to the
%% gateway (`gooey_edge_gateway`) on one of the configured control-plane
%% nodes, loads its snapshot - certificates, challenges, the routing table -
%% then applies each push: a renewed certificate is served from the next
%% handshake on, and a target that became ready or started draining is
%% routed (or not) from the next request on. No restart, no polling.
%%
%% If the gateway goes away - the control plane restarting, a netsplit - the
%% edge keeps serving exactly what it has (certificates *and* routes) and
%% says so loudly; it resubscribes (another node, or the same one once it's
%% back) with backoff, and the fresh snapshot covers anything missed.
%%
%% The wire format is documented in the control plane's
%% `control_plane_edge_gateway_ffi.erl`.
-module(edge_proxy_control).
-behaviour(gen_server).

-export([start_link/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-define(SNAPSHOT_TIMEOUT_MS, 5000).
-define(MIN_BACKOFF_MS, 500).
-define(MAX_BACKOFF_MS, 30000).

-record(state, {
    nodes :: [node()],
    next = 1 :: pos_integer(),
    gateway = none :: none | {pid(), reference()},
    waiting = none :: none | reference(),
    backoff = ?MIN_BACKOFF_MS :: pos_integer()
}).

start_link(Nodes) ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, Nodes, []).

init(Nodes) ->
    self() ! subscribe,
    {ok, #state{nodes = [to_node(N) || N <- Nodes]}}.

handle_call(_, _, State) -> {reply, ok, State}.
handle_cast(_, State) -> {noreply, State}.

handle_info(subscribe, #state{nodes = []} = State) ->
    {noreply, State};
handle_info(subscribe, #state{nodes = Nodes, next = Next} = State) ->
    Node = lists:nth(Next, Nodes),
    _ = Node =:= node() orelse net_kernel:connect_node(Node),
    {gooey_edge_gateway, Node} ! {gooey_edge, subscribe, self()},
    Timer = make_ref(),
    erlang:send_after(?SNAPSHOT_TIMEOUT_MS, self(), {snapshot_timeout, Timer}),
    {noreply, State#state{waiting = Timer, next = Next rem length(Nodes) + 1}};

handle_info({snapshot_timeout, Timer}, #state{waiting = Timer} = State) ->
    {noreply, retry(State#state{waiting = none})};
handle_info({snapshot_timeout, _}, State) ->
    {noreply, State};

handle_info({gooey_edge_snapshot, Gateway, Certs, Challenges}, State) ->
    edge_proxy_store:replace_certs(Certs),
    edge_proxy_store:replace_challenges(Challenges),
    edge_proxy_store:set_gateway(Gateway),
    Monitored = case State#state.gateway of
        {Gateway, _} = Same -> Same;
        {_, OldRef} -> erlang:demonitor(OldRef, [flush]), {Gateway, erlang:monitor(process, Gateway)};
        none -> {Gateway, erlang:monitor(process, Gateway)}
    end,
    logger:info("edge: subscribed to ~p: ~b certificates", [node(Gateway), length(Certs)]),
    {noreply, State#state{gateway = Monitored, waiting = none, backoff = ?MIN_BACKOFF_MS}};

handle_info({gooey_edge_routes, Epoch, Hosts, Groups}, State) ->
    handle_transitions(edge_proxy_table:replace(Epoch, Hosts, Groups)),
    {noreply, State};
handle_info({gooey_edge_group, Epoch, AppId, Port, Seq, Targets}, State) ->
    case edge_proxy_table:apply_group(Epoch, AppId, Port, Seq, Targets) of
        {applied, Transitions} -> handle_transitions(Transitions);
        {stale, _} -> edge_proxy_metrics:inc({routing, stale_update})
    end,
    {noreply, State};
handle_info({gooey_edge_group_removed, Epoch, AppId, Port, Seq}, State) ->
    case edge_proxy_table:remove_group(Epoch, AppId, Port, Seq) of
        {applied, Transitions} -> handle_transitions(Transitions);
        {stale, _} -> edge_proxy_metrics:inc({routing, stale_update})
    end,
    {noreply, State};
handle_info({gooey_edge_hosts, Epoch, Seq, Added, Removed}, State) ->
    case edge_proxy_table:apply_hosts(Epoch, Seq, Added, Removed) of
        applied -> ok;
        stale -> edge_proxy_metrics:inc({routing, stale_update})
    end,
    {noreply, State};

handle_info({gooey_edge_cert, Domain, Chain, Key}, State) ->
    case edge_proxy_store:put_cert(Domain, Chain, Key) of
        ok -> ok;
        {error, Reason} -> logger:warning("edge: bad certificate for ~ts: ~p", [Domain, Reason])
    end,
    {noreply, State};
handle_info({gooey_edge_cert_removed, Domain}, State) ->
    edge_proxy_store:remove_cert(Domain),
    {noreply, State};
handle_info({gooey_edge_challenge, Token, KeyAuth}, State) ->
    edge_proxy_store:put_challenge(Token, KeyAuth),
    {noreply, State};
handle_info({gooey_edge_challenge_removed, Token}, State) ->
    edge_proxy_store:remove_challenge(Token),
    {noreply, State};

handle_info({'DOWN', Ref, process, _, Reason}, #state{gateway = {_, Ref}} = State) ->
    logger:error("edge: LOST the control-plane gateway (~p). Still serving the last "
                 "known certificates and routing table; resubscribing", [Reason]),
    edge_proxy_store:clear_gateway(),
    {noreply, retry(State#state{gateway = none})};

handle_info(_, State) ->
    {noreply, State}.

%% What a routing update did to the table: logged (these are the deploy
%% events - rare), and the draining and removals handed to the connection
%% tracker, which owns what happens to a target's open connections.
handle_transitions(Transitions) ->
    lists:foreach(fun
        ({Key, {state, From, #{state := To} = T}}) ->
            logger:info("edge: target ~ts ~p -> ~p (~ts)", [maps:get(id, T), From, To, route(Key)]),
            state_change(Key, From, To, T);
        ({Key, {added, T}}) ->
            logger:info("edge: target ~ts added, ~p (~ts)", [maps:get(id, T), maps:get(state, T), route(Key)]);
        ({Key, {removed, T}}) ->
            logger:info("edge: target ~ts removed (~ts)", [maps:get(id, T), route(Key)]),
            edge_proxy_health:forget(maps:get(id, T)),
            edge_proxy_conns:target_removed(Key, T);
        ({Key, {updated, T}}) ->
            logger:info("edge: target ~ts updated, release ~p (~ts)",
                        [maps:get(id, T), maps:get(release, T), route(Key)])
    end, Transitions).

%% What moving between states means beyond the table itself:
%%   - draining: no new connections; its upgraded ones are tracked and
%%     eventually closed (edge_proxy_conns);
%%   - unhealthy (the control plane says so): whatever is in flight on it is
%%     aborted so it fails over at once, idle connections are closed, upgraded
%%     ones told to reconnect (edge_proxy_health:eject);
%%   - ready again after being unhealthy: slow start; ready again after being
%%     drained: the drain is off.
state_change(Key, _From, draining, T) ->
    edge_proxy_conns:target_draining(Key, T);
state_change(_Key, _From, unhealthy, T) ->
    edge_proxy_health:eject(T);
state_change(_Key, unhealthy, ready, #{id := Id}) ->
    edge_proxy_health:rejoin(Id);
state_change(_Key, draining, ready, #{id := Id}) ->
    edge_proxy_conns:target_undrained(Id);
state_change(_, _, _, _) ->
    ok.

route({AppId, Port}) -> io_lib:format("~ts:~b", [AppId, Port]).

retry(#state{backoff = Backoff} = State) ->
    Jittered = Backoff div 2 + rand:uniform(Backoff div 2 + 1),
    erlang:send_after(Jittered, self(), subscribe),
    State#state{backoff = min(Backoff * 2, ?MAX_BACKOFF_MS)}.

to_node(N) when is_atom(N) -> N;
to_node(N) when is_binary(N) -> binary_to_atom(N).
