%% The wire format between edge nodes and `control_plane/edge/gateway`:
%% plain Erlang terms over distributed Erlang, so the edge (a separate
%% release) needs nothing from the control plane's code. Edges send to
%% the registered name `gooey_edge_gateway` on a control-plane node:
%%
%%   {gooey_edge, subscribe, EdgePid}
%%   {gooey_edge, challenge, ReplyPid, Ref, Token}
%%
%% and receive (all strings are binaries):
%%
%%   {gooey_edge_snapshot, GatewayPid, [{Domain, ChainPem, KeyDer}], [{Token, KeyAuth}]}
%%   {gooey_edge_cert, Domain, ChainPem, KeyDer}
%%   {gooey_edge_cert_removed, Domain}
%%   {gooey_edge_challenge, Token, KeyAuth}
%%   {gooey_edge_challenge_removed, Token}
%%   {gooey_edge_challenge_reply, Ref, {ok, KeyAuth} | {error, nil}}
%%
%% and the routing table (docs/edge-routing.md):
%%
%%   {gooey_edge_routes, Epoch, Hosts, Routes}              replace it all
%%   {gooey_edge_group, Epoch, AppId, Port, Seq, Targets}   one route's targets
%%   {gooey_edge_group_removed, Epoch, AppId, Port, Seq}
%%   {gooey_edge_hosts, Epoch, Seq, Added, Removed}
%%
%% with Hosts = [{Host, AppId, Port}], Routes = [{AppId, Port, Seq, Targets}]
%% and a target {target, Id, Node, Address, Port, State, Release} (State:
%% `starting | ready | draining`). A snapshot comes right after the first one
%% above on subscribing, and again on every resync.
%%
%% Changes inside the control plane ring the doorbell:
%%
%%   {gooey_edge, routes_changed}     (see `ring/0`)
-module(control_plane_edge_gateway_ffi).

-export([name/0, epoch/0, decode/1, send_snapshot/3, send_event/2, reply_challenge/3,
         safe_send/2, ring/0]).

name() -> gooey_edge_gateway.

%% New for every gateway process: the routing messages are only comparable
%% within one.
epoch() -> erlang:system_time(microsecond).

decode({gooey_edge, subscribe, Pid}) when is_pid(Pid) ->
    {subscribe, Pid};
decode({gooey_edge, challenge, Pid, Ref, Token}) when is_pid(Pid), is_binary(Token) ->
    {challenge, Pid, Ref, Token};
decode({gooey_edge, routes_changed}) ->
    routes_changed;
decode(_) ->
    unknown.

send_snapshot(Pid, Certs, Challenges) ->
    Pid ! {gooey_edge_snapshot, self(), Certs, Challenges},
    nil.

%% `Event` is a `control_plane/edge/event.EdgeEvent`.
send_event(Pid, {cert_issued, Domain, Chain, Key}) ->
    Pid ! {gooey_edge_cert, Domain, Chain, Key}, nil;
send_event(Pid, {cert_removed, Domain}) ->
    Pid ! {gooey_edge_cert_removed, Domain}, nil;
send_event(Pid, {challenge_added, Token, KeyAuth}) ->
    Pid ! {gooey_edge_challenge, Token, KeyAuth}, nil;
send_event(Pid, {challenge_removed, Token}) ->
    Pid ! {gooey_edge_challenge_removed, Token}, nil;
send_event(Pid, {routes_snapshot, Epoch, Hosts, Routes}) ->
    Pid ! {gooey_edge_routes, Epoch, Hosts, Routes}, nil;
send_event(Pid, {route_changed, Epoch, App, Port, Seq, Targets}) ->
    Pid ! {gooey_edge_group, Epoch, App, Port, Seq, Targets}, nil;
send_event(Pid, {route_gone, Epoch, App, Port, Seq}) ->
    Pid ! {gooey_edge_group_removed, Epoch, App, Port, Seq}, nil;
send_event(Pid, {hosts_changed, Epoch, Seq, Added, Removed}) ->
    Pid ! {gooey_edge_hosts, Epoch, Seq, Added, Removed}, nil.

reply_challenge(Pid, Ref, Result) ->
    Pid ! {gooey_edge_challenge_reply, Ref, Result}, nil.

%% Sends to a registered name only if it's there: a gateway that isn't
%% running (restarting) is not an error for the sender.
safe_send(Name, Msg) ->
    case whereis(Name) of
        undefined -> nil;
        Pid -> Pid ! Msg, nil
    end.

%% "What the edges route by just changed" - rung by the persistence functions
%% that change instances and domains. A no-op when no gateway runs here.
ring() ->
    case whereis(gooey_edge_gateway) of
        undefined -> nil;
        Pid -> Pid ! {gooey_edge, routes_changed}, nil
    end.
