%% v3: changes the state *shape* - appends a `label` field (default
%% <<"default">>). Every live connection's state has to be migrated from
%% the 5-tuple `{state, 1, Sock, Count, Buf}` to the 6-tuple
%% `{state, 2, Sock, Count, Buf, Label}` during the upgrade, and back
%% again on a rollback - by this version's own `code_change({down, _})`,
%% since OTP runs the downgrade in the newer code. The "upgrade that
%% changes the state shape" scenario.
-module(ws_conn).
-behaviour(gen_server).
-export([start_link/1, go/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

-define(TAG, <<"v3">>).
-record(state, {vsn = 2, sock, count = 0, buf = <<>>, label = <<"default">>}).

start_link(Sock) -> gen_server:start_link(?MODULE, Sock, []).
go(Pid) -> gen_server:cast(Pid, go).

init(Sock) ->
    ok = pg:join(ws_conns, self()),
    {ok, #state{sock = Sock}}.

handle_call(_Req, _From, S) -> {reply, ok, S}.

handle_cast(go, S = #state{sock = Sock}) ->
    inet:setopts(Sock, [{active, once}]),
    {noreply, S};
handle_cast(_Msg, S) -> {noreply, S}.

handle_info({tcp, Sock, Data}, S = #state{sock = Sock, buf = Buf}) ->
    case drain(<<Buf/binary, Data/binary>>, S) of
        {ok, S1} ->
            inet:setopts(Sock, [{active, once}]),
            {noreply, S1};
        {stop, S1} ->
            {stop, normal, S1}
    end;
handle_info({tcp_closed, _}, S) -> {stop, normal, S};
handle_info({tcp_error, _, _}, S) -> {stop, normal, S};
handle_info(_Other, S) -> {noreply, S}.

terminate(_Reason, _S) -> ok.

%% Upgrade: fill in the fields an older state lacks. Downgrade
%% (`{down, _}`): drop the fields this version doesn't know about.
%% Dispatching on the tuple's own size/version tag rather than the
%% `OldVsn` argument is what lets this stay correct across skipped or
%% repeated versions.
code_change({down, _}, S, _Extra) -> {ok, downgrade(S)};
code_change(_Old, S, _Extra) -> {ok, upgrade(S)}.

upgrade(S) when tuple_size(S) =:= 5 ->
    %% {state, 1, Sock, Count, Buf} -> {state, 2, Sock, Count, Buf, Label}
    list_to_tuple(tuple_to_list(setelement(2, S, 2)) ++ [<<"default">>]);
upgrade(S) -> S.

%% Back to v1's shape: drop `label`.
downgrade({state, 2, Sock, Count, Buf, _Label}) -> {state, 1, Sock, Count, Buf};
downgrade(S) -> S.

drain(Bin, S) ->
    case ws_frame:decode(Bin) of
        more -> {ok, S#state{buf = Bin}};
        {ok, text, Payload, Rest} -> drain(Rest, handle_text(Payload, S));
        {ok, ping, Payload, Rest} -> send(S, pong, Payload), drain(Rest, S);
        {ok, close, _, _} -> send(S, close, <<>>), {stop, S};
        {ok, _, _, Rest} -> drain(Rest, S)
    end.

handle_text(<<"msg">>, S = #state{count = C}) ->
    N = C + 1,
    send(S, text, <<(integer_to_binary(N))/binary, "|", (?TAG)/binary>>),
    S#state{count = N};
handle_text(<<"info">>, S = #state{count = C, vsn = V, label = L}) ->
    send(S, text, <<"count=", (integer_to_binary(C))/binary, ";state_vsn=", (integer_to_binary(V))/binary,
                    ";label=", L/binary>>),
    S;
handle_text(<<"sleep:", Ms/binary>>, S) ->
    timer:sleep(binary_to_integer(Ms)),
    send(S, text, <<"slept">>),
    S;
handle_text(_Other, S) ->
    send(S, text, <<"unknown">>),
    S.

send(#state{sock = Sock}, Op, Payload) ->
    gen_tcp:send(Sock, ws_frame:encode(Op, Payload)).
