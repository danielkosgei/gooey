%% The edge's subscription to the control plane (docs/edge-tls.md
%% §Edges): subscribes to the gateway (`gooey_edge_gateway`) on one of
%% the configured control-plane nodes, loads its snapshot into the store,
%% then applies each push - a renewed certificate is served from the next
%% handshake on, no restart. If the gateway goes away the edge keeps
%% serving what it has and resubscribes (another node, or the same one
%% once it's back) with backoff; the fresh snapshot covers anything missed.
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
    logger:warning("edge: control-plane gateway went away (~p); still serving cached certificates", [Reason]),
    edge_proxy_store:clear_gateway(),
    {noreply, retry(State#state{gateway = none})};

handle_info(_, State) ->
    {noreply, State}.

retry(#state{backoff = Backoff} = State) ->
    Jittered = Backoff div 2 + rand:uniform(Backoff div 2 + 1),
    erlang:send_after(Jittered, self(), subscribe),
    State#state{backoff = min(Backoff * 2, ?MAX_BACKOFF_MS)}.

to_node(N) when is_atom(N) -> N;
to_node(N) when is_binary(N) -> binary_to_atom(N).
