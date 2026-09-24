%% v4: a *broken* upgrade on top of v3 - appends yet another state field
%% (`seen`, so a rollback has to down-migrate a changed state shape, not
%% just reload code) and adds a handler bug: the "poison" message crashes
%% the connection process. Loads fine, migrates fine, and only misbehaves
%% once traffic exercises it - exactly the failure the post-upgrade
%% health gate exists to catch.
-module(ws_conn).
-behaviour(gen_server).
-export([start_link/1, go/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

-define(TAG, <<"v4">>).
-define(STATE_SIZE, 7).
-record(state, {vsn = 3, sock, count = 0, buf = <<>>, label = <<"default">>, seen = 0}).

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

code_change({down, _}, S, _Extra) -> {ok, truncate(S)};
code_change(_Old, S, _Extra) -> {ok, upgrade(S)}.

upgrade(S) when tuple_size(S) =:= 5 ->
    upgrade(list_to_tuple(tuple_to_list(setelement(2, S, 2)) ++ [<<"default">>]));
upgrade(S) when tuple_size(S) =:= 6 ->
    list_to_tuple(tuple_to_list(setelement(2, S, 3)) ++ [0]);
upgrade(S) -> S.

truncate(S) when tuple_size(S) > ?STATE_SIZE ->
    list_to_tuple(lists:sublist(tuple_to_list(S), ?STATE_SIZE));
truncate(S) -> S.

drain(Bin, S) ->
    case ws_frame:decode(Bin) of
        more -> {ok, S#state{buf = Bin}};
        {ok, text, Payload, Rest} -> drain(Rest, handle_text(Payload, S));
        {ok, ping, Payload, Rest} -> send(S, pong, Payload), drain(Rest, S);
        {ok, close, _, _} -> send(S, close, <<>>), {stop, S};
        {ok, _, _, Rest} -> drain(Rest, S)
    end.

handle_text(<<"msg">>, S = #state{count = C, seen = Seen}) ->
    N = C + 1,
    send(S, text, <<(integer_to_binary(N))/binary, "|", (?TAG)/binary>>),
    S#state{count = N, seen = Seen + 1};
handle_text(<<"poison">>, _S) ->
    %% The bug this scenario ships.
    exit(simulated_handler_bug);
handle_text(<<"info">>, S = #state{count = C, vsn = V, label = L, seen = Seen}) ->
    send(S, text, <<"count=", (integer_to_binary(C))/binary, ";state_vsn=", (integer_to_binary(V))/binary,
                    ";label=", L/binary, ";seen=", (integer_to_binary(Seen))/binary>>),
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
