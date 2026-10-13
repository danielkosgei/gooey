%% An upgraded connection (WebSocket, mostly), carried both ways without
%% the edge looking inside it - after the instance answered `101`, the two
%% sockets are joined for the rest of the connection's life.
%%
%% Sticky by construction: the instance was chosen once, for the upgrade,
%% and this connection never talks to another. Cowboy does the handshake
%% on the client side and, on `{switch_protocol, ...}`, hands the whole
%% socket to `takeover/7` here - so it's one process per connection, owning
%% both sockets, with `{active, once}` relaying in each direction: a slow
%% reader on either side slows the other down, nothing queues without
%% bound, and when either side closes both do.
%%
%% Draining (edge_proxy_conns): a target being drained sends this process
%% `going_away`. For a WebSocket the edge then closes properly - a close
%% frame with code 1001 to the client - but it can only write one where a
%% frame isn't half-sent, so the instance's side of the stream is followed
%% frame by frame (`track/2`) and the close is sent at the next boundary.
-module(edge_proxy_splice).

-export([start/5, takeover/7]).

-define(CLOSE_GOING_AWAY, <<16#88, 2, 1001:16>>).
%% After sending the close frame, how long the client has to answer.
-define(CLOSE_WAIT_MS, 2000).
%% If a boundary doesn't come within this long, the connection is cut.
-define(BOUNDARY_WAIT_MS, 5000).

-record(s, {
    socket, transport, up, ws,
    tracking = {hdr, <<>>},          %% where the instance's stream is, frame-wise
    going = no,                      %% no | {pending, Deadline} | {closing, Deadline}
    key, target_id, idle_ms,
    msgs
}).

%% Called by the request process after the instance's 101: gives the
%% upstream socket to the connection process, registers the connection, and
%% tells cowboy to switch protocols with the instance's headers. Returns
%% after the message is sent.
start(Req = #{pid := ConnPid, streamid := StreamID}, Headers, UpSock, Key, TargetId) ->
    ok = gen_tcp:controlling_process(UpSock, ConnPid),
    %% Counted before the client hears the upgrade happened (see
    %% edge_proxy_conns:register/3).
    ok = edge_proxy_conns:register(ConnPid, Key, TargetId),
    Info = #{up => UpSock, key => Key, target_id => TargetId,
             ws => websocket_request(Req), idle_ms => edge_proxy_config:get(upgrade_idle_ms)},
    ConnPid ! {{ConnPid, StreamID}, {switch_protocol, Headers, ?MODULE, Info}},
    ok.

websocket_request(Req) ->
    case cowboy_req:header(<<"upgrade">>, Req) of
        undefined -> false;
        V -> string:lowercase(V) =:= <<"websocket">>
    end.

%% ------------------------------------------------------------ takeover

%% Cowboy's callback, in the connection process. `Buffer`: bytes the client
%% sent after its request that cowboy had already read.
takeover(_Parent, Ref, Socket, Transport, _Opts, Buffer, Info) ->
    #{up := Up, key := Key, target_id := TargetId, ws := Ws, idle_ms := IdleMs} = Info,
    %% This connection no longer counts against the listener's own limit.
    ranch:remove_connection(Ref),
    State = #s{socket = Socket, transport = Transport, up = Up, ws = Ws, key = Key,
               target_id = TargetId, idle_ms = IdleMs, msgs = Transport:messages()},
    case Buffer of
        <<>> -> ok;
        _ -> _ = gen_tcp:send(Up, Buffer)
    end,
    _ = inet:setopts(Up, [{active, once}, {packet, raw}]),
    _ = Transport:setopts(Socket, [{active, once}]),
    Reason = loop(State),
    edge_proxy_metrics:inc({ws_closed, Reason}),
    _ = gen_tcp:close(Up),
    _ = Transport:close(Socket),
    ok.

%% Returns why the connection ended.
loop(#s{socket = Socket, transport = Transport, up = Up, msgs = {Ok, Closed, Error, _}} = S) ->
    receive
        {Ok, Socket, Data} ->
            case gen_tcp:send(Up, Data) of
                ok ->
                    _ = Transport:setopts(Socket, [{active, once}]),
                    loop(S);
                {error, _} -> upstream_closed
            end;
        {Closed, Socket} -> client_closed;
        {Error, Socket, _} -> client_error;
        {tcp, Up, Data} -> from_upstream(Data, S);
        {tcp_closed, Up} -> upstream_closed;
        {tcp_error, Up, _} -> upstream_error;
        going_away -> going_away(S)
    after timeout(S) ->
        case S#s.going of
            no -> idle;
            _ -> going_away_cut
        end
    end.

%% How long to wait for the next thing: the idle limit, or, while a close
%% is in progress, what's left of its deadline.
timeout(#s{going = no, idle_ms = Idle}) -> Idle;
timeout(#s{going = {_, Deadline}}) -> max(0, Deadline - now_ms()).

from_upstream(Data, #s{socket = Socket, transport = Transport, up = Up} = S) ->
    case Transport:send(Socket, Data) of
        {error, _} -> client_error;
        ok ->
            S1 = case S#s.ws of
                true -> S#s{tracking = track(Data, S#s.tracking)};
                false -> S
            end,
            _ = inet:setopts(Up, [{active, once}]),
            case S1 of
                #s{going = {pending, _}, tracking = {hdr, <<>>}} -> send_close(S1);
                _ -> loop(S1)
            end
    end.

%% -------------------------------------------------------------- draining

going_away(#s{ws = false}) ->
    %% Nothing to say it with: just close.
    going_away;
going_away(#s{going = no, tracking = {hdr, <<>>}} = S) ->
    send_close(S);
going_away(#s{going = no} = S) ->
    %% A frame is half-sent: wait for it to end.
    loop(S#s{going = {pending, now_ms() + ?BOUNDARY_WAIT_MS}});
going_away(S) ->
    loop(S).

%% The close frame, 1001, to the client; then wait (briefly) for it to
%% close its side.
send_close(#s{socket = Socket, transport = Transport} = S) ->
    case Transport:send(Socket, ?CLOSE_GOING_AWAY) of
        ok -> loop_closing(S#s{going = {closing, now_ms() + ?CLOSE_WAIT_MS}});
        {error, _} -> going_away
    end.

%% Closing: forward the client's replies up (its close echo), drop the
%% instance's, until the client closes or the wait is over.
loop_closing(#s{socket = Socket, transport = Transport, up = Up,
                msgs = {Ok, Closed, Error, _}, going = {closing, Deadline}} = S) ->
    _ = Transport:setopts(Socket, [{active, once}]),
    receive
        {Ok, Socket, Data} -> _ = gen_tcp:send(Up, Data), loop_closing(S);
        {Closed, Socket} -> going_away;
        {Error, Socket, _} -> going_away;
        {tcp, Up, _} -> _ = inet:setopts(Up, [{active, once}]), loop_closing(S);
        {tcp_closed, Up} -> going_away;
        {tcp_error, Up, _} -> going_away
    after max(0, Deadline - now_ms()) ->
        going_away
    end.

%% ------------------------------------------------- WebSocket frame tracking

%% Follows the instance's stream by frames, to know when it is between
%% two. `{hdr, Buffer}`: reading a frame header (`<<>>`: at a boundary);
%% `{payload, Left}`: that many payload bytes to go. (Frames from a server
%% aren't masked; a masked one is handled anyway.)
track(<<>>, State) -> State;
track(Data, {payload, Left}) when byte_size(Data) >= Left ->
    <<_:Left/binary, Rest/binary>> = Data,
    track(Rest, {hdr, <<>>});
track(Data, {payload, Left}) ->
    {payload, Left - byte_size(Data)};
track(Data, {hdr, Buffer}) ->
    Bytes = <<Buffer/binary, Data/binary>>,
    case frame_header(Bytes) of
        need_more -> {hdr, Bytes};
        {HeaderLen, PayloadLen} ->
            Total = HeaderLen + PayloadLen,
            case byte_size(Bytes) >= Total of
                true ->
                    <<_:Total/binary, Rest/binary>> = Bytes,
                    track(Rest, {hdr, <<>>});
                false ->
                    {payload, Total - byte_size(Bytes)}
            end
    end.

frame_header(<<_:8, Mask:1, Len:7, Rest/binary>>) ->
    MaskBytes = Mask * 4,
    case Len of
        126 when byte_size(Rest) >= 2 ->
            <<L:16, _/binary>> = Rest, {4 + MaskBytes, L};
        127 when byte_size(Rest) >= 8 ->
            <<L:64, _/binary>> = Rest, {10 + MaskBytes, L};
        L when L < 126 -> {2 + MaskBytes, L};
        _ -> need_more
    end;
frame_header(_) -> need_more.

now_ms() -> erlang:monotonic_time(millisecond).
