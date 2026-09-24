%% Baseline (v1): the connection-holding process. One gen_server per
%% WebSocket connection, holding the socket plus a per-connection message
%% counter - the "state that must survive an upgrade" the harness checks
%% by asking every client to verify its replies keep counting up.
%%
%% State is an *append-only* tuple record with an explicit version tag as
%% its second element (`{state, Vsn, Sock, Count, Buf, ...}`) - the
%% convention every version of this module (and every real app author,
%% see docs/hot-upgrade-app-authors.md) follows: new fields are only ever
%% added at the end, and every version's `code_change/3` can *downgrade*
%% by truncating fields it doesn't know about. That's what makes rollback
%% work: on a downgrade OTP calls `code_change/3` in the *older* code,
%% which has never heard of the newer fields but can still drop them.
-module(ws_conn).
-behaviour(gen_server).
-export([start_link/1, go/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

-define(TAG, <<"v1">>).
-define(STATE_SIZE, 5).
-record(state, {vsn = 1, sock, count = 0, buf = <<>>}).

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

%% Append-only state: an upgrade only ever needs to fill in fields the
%% older state lacks; a downgrade only ever needs to drop the ones this
%% version doesn't know about.
code_change({down, _}, S, _Extra) -> {ok, truncate(S)};
code_change(_Old, S, _Extra) -> {ok, S}.

truncate(S) when tuple_size(S) > ?STATE_SIZE ->
    setelement(2, list_to_tuple(lists:sublist(tuple_to_list(S), ?STATE_SIZE)), 1);
truncate(S) -> S.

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
handle_text(<<"info">>, S = #state{count = C, vsn = V}) ->
    send(S, text, <<"count=", (integer_to_binary(C))/binary, ";state_vsn=", (integer_to_binary(V))/binary>>),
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
