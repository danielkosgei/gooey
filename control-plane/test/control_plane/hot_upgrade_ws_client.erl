%% Load client for the connection-draining harness: opens N real
%% WebSocket connections to the fixture app and keeps each one busy with
%% numbered messages, verifying the *server-side* per-connection counter
%% in every reply continues exactly where it left off - the proof that a
%% connection's process state survived a hot upgrade - and recording
%% every disconnect (close frame, TCP close/reset, timeout) and every gap
%% in the sequence. Self-contained (its own RFC 6455 client framing) so
%% it needs nothing from the fixture app's code path.
%%
%% One client process per connection, strictly request/response (send a
%% frame, wait for its reply) - which is also what makes a "stuck"
%% server-side handler visible: that client just stops making progress.
-module(hot_upgrade_ws_client).
-export([run/3, stop/1, stats/1, tags/1, command_all/2, command_subset/4, cast_subset/4, disconnect_reasons/1]).

-define(REPLY_TIMEOUT, 15000).

%% run(Port, N, IntervalMs) -> Handle
run(Port, N, IntervalMs) ->
    Tab = ets:new(ws_client_stats, [public, set, {write_concurrency, true}]),
    [ets:insert(Tab, {K, 0}) || K <- [connected, disconnects, gaps, messages, errors]],
    Clients = [spawn(fun() -> client(Port, Tab, IntervalMs) end) || _ <- lists:seq(1, N)],
    Handle = {Tab, Clients},
    wait_connected(Handle, N, 30000),
    Handle.

wait_connected(Handle = {Tab, _}, N, Timeout) ->
    Deadline = erlang:monotonic_time(millisecond) + Timeout,
    wait_loop(Tab, N, Deadline, Handle).

wait_loop(Tab, N, Deadline, Handle) ->
    [{connected, C}] = ets:lookup(Tab, connected),
    [{errors, E}] = ets:lookup(Tab, errors),
    if
        C + E >= N -> ok;
        true ->
            case erlang:monotonic_time(millisecond) > Deadline of
                true -> ok;
                false -> timer:sleep(50), wait_loop(Tab, N, Deadline, Handle)
            end
    end.

stop({Tab, Clients}) ->
    [C ! stop || C <- Clients],
    timer:sleep(200),
    Stats = stats({Tab, Clients}),
    Stats.

stats({Tab, _}) ->
    [{atom_to_binary(K, utf8), V} || {K, V} <- ets:tab2list(Tab), is_atom(K), is_integer(V)].

%% Distinct server version tags ("v1", "v2", ...) any client has seen in a reply.
tags({Tab, _}) ->
    lists:sort([Tag || {{tag, Tag}, _} <- ets:tab2list(Tab)]).

disconnect_reasons({Tab, _}) ->
    lists:sort([unicode:characters_to_binary(io_lib:format("~p", [R])) || {{disconnect, _}, R} <- ets:tab2list(Tab)]).

%% Sends `Text` on every client (in parallel) and returns their replies.
command_all({_Tab, Clients}, Text) ->
    ask(Clients, Text).

%% Fire-and-forget: sends `Text` on a subset without waiting for the reply
%% (used to park connections in a long handler call while an upgrade runs).
cast_subset({_Tab, Clients}, Skip, Count, Text) ->
    [C ! {cmd, Text, undefined} || C <- lists:sublist(Clients, Skip + 1, Count)],
    nil.

%% Sends `Text` on the first `Count` clients only (offset by `Skip`).
command_subset({_Tab, Clients}, Skip, Count, Text) ->
    ask(lists:sublist(Clients, Skip + 1, Count), Text).

ask(Clients, Text) ->
    Self = self(),
    Ref = make_ref(),
    [C ! {cmd, Text, {Self, Ref}} || C <- Clients],
    Deadline = erlang:monotonic_time(millisecond) + ?REPLY_TIMEOUT + 2000,
    [receive {Ref, Reply} -> Reply
     after max(0, Deadline - erlang:monotonic_time(millisecond)) -> <<"no-reply">> end || _ <- Clients].

client(Port, Tab, IntervalMs) ->
    case connect(Port) of
        {ok, Sock} ->
            ets:update_counter(Tab, connected, 1),
            loop(#{sock => Sock, buf => <<>>, last => 0, tab => Tab, interval => IntervalMs});
        {error, Reason} ->
            ets:update_counter(Tab, errors, 1),
            ets:insert(Tab, {{connect_error, self()}, Reason})
    end.

connect(Port) ->
    case gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}, {nodelay, true}], 10000) of
        {ok, Sock} ->
            Key = base64:encode(crypto:strong_rand_bytes(16)),
            Req = ["GET / HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n",
                   "Sec-WebSocket-Key: ", Key, "\r\nSec-WebSocket-Version: 13\r\n\r\n"],
            ok = gen_tcp:send(Sock, Req),
            case read_handshake(Sock, <<>>) of
                ok -> {ok, Sock};
                Other -> gen_tcp:close(Sock), {error, Other}
            end;
        {error, R} -> {error, R}
    end.

read_handshake(Sock, Acc) ->
    case binary:match(Acc, <<"\r\n\r\n">>) of
        nomatch ->
            case gen_tcp:recv(Sock, 0, 10000) of
                {ok, D} -> read_handshake(Sock, <<Acc/binary, D/binary>>);
                {error, R} -> {error, R}
            end;
        _ ->
            case binary:match(Acc, <<"101">>) of nomatch -> {bad_handshake, Acc}; _ -> ok end
    end.

loop(S = #{interval := Interval}) ->
    receive
        stop -> gen_tcp:close(maps:get(sock, S));
        {cmd, Text, From} -> loop(do_cmd(Text, From, S))
    after Interval ->
        loop(do_cmd(<<"msg">>, undefined, S))
    end.

do_cmd(Text, From, S = #{sock := Sock, tab := Tab}) ->
    ok = gen_tcp:send(Sock, encode(text, Text)),
    case await_text(S) of
        {ok, Reply, S1} ->
            case Text of
                <<"msg">> -> S2 = check_sequence(Reply, S1), reply(From, Reply), S2;
                _ -> reply(From, Reply), S1
            end;
        {closed, Reason} ->
            ets:update_counter(Tab, disconnects, 1),
            ets:insert(Tab, {{disconnect, self()}, Reason}),
            reply(From, <<"disconnected">>),
            exit(normal)
    end.

reply(undefined, _) -> ok;
reply({Pid, Ref}, Reply) -> Pid ! {Ref, Reply}.

%% Replies to "msg" are "<count>|<tag>" - the count must be exactly the
%% previous one plus one.
check_sequence(Reply, S = #{last := Last, tab := Tab}) ->
    ets:update_counter(Tab, messages, 1),
    case binary:split(Reply, <<"|">>) of
        [CountBin, Tag] ->
            Count = binary_to_integer(CountBin),
            ets:insert(Tab, {{tag, Tag}, true}),
            case Count =:= Last + 1 of
                true -> ok;
                false -> ets:update_counter(Tab, gaps, 1)
            end,
            S#{last := Count};
        _ ->
            ets:update_counter(Tab, errors, 1),
            S
    end.

await_text(S = #{sock := Sock, buf := Buf}) ->
    case decode(Buf) of
        {ok, text, Payload, Rest} -> {ok, Payload, S#{buf := Rest}};
        {ok, close, _, _} -> {closed, close_frame};
        {ok, _Other, _, Rest} -> await_text(S#{buf := Rest});
        more ->
            case gen_tcp:recv(Sock, 0, ?REPLY_TIMEOUT) of
                {ok, Data} -> await_text(S#{buf := <<Buf/binary, Data/binary>>});
                {error, R} -> {closed, R}
            end
    end.

%% --- framing ---------------------------------------------------------

encode(text, Payload) ->
    Len = byte_size(Payload),
    Key = crypto:strong_rand_bytes(4),
    <<1:1, 0:3, 1:4, 1:1, Len:7, Key/binary, (mask(Payload, Key))/binary>>.

decode(<<_Fin:1, _:3, Op:4, 0:1, Len7:7, Rest/binary>>) ->
    case ext_len(Len7, Rest) of
        more -> more;
        {Len, Rest1} ->
            case Rest1 of
                <<Body:Len/binary, Tail/binary>> -> {ok, opname(Op), Body, Tail};
                _ -> more
            end
    end;
decode(_) -> more.

ext_len(126, <<L:16, Rest/binary>>) -> {L, Rest};
ext_len(126, _) -> more;
ext_len(127, <<L:64, Rest/binary>>) -> {L, Rest};
ext_len(127, _) -> more;
ext_len(L, Rest) -> {L, Rest}.

opname(1) -> text;
opname(8) -> close;
opname(9) -> ping;
opname(10) -> pong;
opname(O) -> {other, O}.

mask(Bin, <<K0, K1, K2, K3>>) -> mask(Bin, {K0, K1, K2, K3}, 0, <<>>).
mask(<<>>, _K, _I, Acc) -> Acc;
mask(<<B, Rest/binary>>, K, I, Acc) ->
    mask(Rest, K, I + 1, <<Acc/binary, (B bxor element((I rem 4) + 1, K))>>).
