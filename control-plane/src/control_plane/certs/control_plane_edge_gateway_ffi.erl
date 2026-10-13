%% The wire format between edge nodes and `control_plane/certs/gateway`:
%% plain Erlang terms over distributed Erlang, so the edge (a separate
%% release) needs nothing from the control plane's code. Edges send to
%% the registered name `gooey_edge_gateway` on a control-plane node:
%%
%%   {gooey_edge, subscribe, EdgePid}
%%   {gooey_edge, route, ReplyPid, Ref, Host}
%%   {gooey_edge, challenge, ReplyPid, Ref, Token}
%%
%% and receive:
%%
%%   {gooey_edge_snapshot, GatewayPid, [{Domain, ChainPem, KeyDer}], [{Token, KeyAuth}]}
%%   {gooey_edge_cert, Domain, ChainPem, KeyDer}
%%   {gooey_edge_cert_removed, Domain}
%%   {gooey_edge_challenge, Token, KeyAuth}
%%   {gooey_edge_challenge_removed, Token}
%%   {gooey_edge_route, Ref, {ok, {Host, Port}} | {error, Reason}}
%%   {gooey_edge_challenge_reply, Ref, {ok, KeyAuth} | {error, nil}}
%%
%% All strings are binaries.
-module(control_plane_edge_gateway_ffi).

-export([name/0, decode/1, send_snapshot/3, send_event/2, reply_route/3,
         reply_challenge/3, safe_send/2]).

name() -> gooey_edge_gateway.

decode({gooey_edge, subscribe, Pid}) when is_pid(Pid) ->
    {subscribe, Pid};
decode({gooey_edge, route, Pid, Ref, Host}) when is_pid(Pid), is_binary(Host) ->
    {route, Pid, Ref, Host};
decode({gooey_edge, challenge, Pid, Ref, Token}) when is_pid(Pid), is_binary(Token) ->
    {challenge, Pid, Ref, Token};
decode(_) ->
    unknown.

send_snapshot(Pid, Certs, Challenges) ->
    Pid ! {gooey_edge_snapshot, self(), Certs, Challenges},
    nil.

%% `Event` is a `control_plane/certs/edge_event.EdgeEvent`.
send_event(Pid, {cert_issued, Domain, Chain, Key}) ->
    Pid ! {gooey_edge_cert, Domain, Chain, Key}, nil;
send_event(Pid, {cert_removed, Domain}) ->
    Pid ! {gooey_edge_cert_removed, Domain}, nil;
send_event(Pid, {challenge_added, Token, KeyAuth}) ->
    Pid ! {gooey_edge_challenge, Token, KeyAuth}, nil;
send_event(Pid, {challenge_removed, Token}) ->
    Pid ! {gooey_edge_challenge_removed, Token}, nil.

%% `Result` is a Gleam `Result(#(String, Int), String)`.
reply_route(Pid, Ref, Result) ->
    Pid ! {gooey_edge_route, Ref, Result}, nil.

reply_challenge(Pid, Ref, Result) ->
    Pid ! {gooey_edge_challenge_reply, Ref, Result}, nil.

%% Sends to a registered name only if it's there: a gateway that isn't
%% running (certificates disabled, or restarting) is not an error for the
%% sender.
safe_send(Name, Msg) ->
    case whereis(Name) of
        undefined -> nil;
        Pid -> Pid ! Msg, nil
    end.
