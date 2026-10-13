%% Upstream connections, reused between requests so a request doesn't pay a
%% TCP handshake to the instance (docs/edge-routing.md §Forwarding).
%%
%% Idle connections are parked per {Host, Port} in ETS; a request takes
%% one with an atomic `ets:take/2` - no process on the path - or connects a
%% new one. Every socket here is *owned* by this process, for a reason a
%% socket makes you learn: a socket closes when its owning process exits,
%% and request processes are short-lived. Borrowers use the socket in
%% passive mode (any process may), and give it back with `checkin/3` or
%% close it with `discard/1`.
%%
%% Reuse is checked, not trusted: a connection the instance closed while it
%% sat idle is noticed (`recv` with a zero timeout says `closed`, or finds
%% unexpected bytes) before a request is written to it. A borrower that
%% dies mid-request never returns its socket; the lease table lets the
%% sweep find and close those.
-module(edge_proxy_pool).
-behaviour(gen_server).

-export([start_link/0, checkout/3, checkout/4, checkin/3, discard/1, purge/2, idle_count/2]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-define(IDLE, edge_proxy_pool_idle).      %% ordered_set {{HostPort, -ParkedAt, Ref}, Socket}
-define(LEASED, edge_proxy_pool_leased).  %% set {Socket, BorrowerPid}
-define(SWEEP_MS, 5000).
-define(MAX_IDLE_PER_TARGET, 64).
-define(IDLE_MS, 30000).

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

init([]) ->
    ets:new(?IDLE, [named_table, public, ordered_set, {write_concurrency, true}]),
    ets:new(?LEASED, [named_table, public, set, {write_concurrency, true}]),
    erlang:send_after(?SWEEP_MS, self(), sweep),
    {ok, nil}.

handle_call(_, _, S) -> {reply, ok, S}.
handle_cast(_, S) -> {noreply, S}.

handle_info(sweep, S) ->
    sweep(),
    erlang:send_after(?SWEEP_MS, self(), sweep),
    {noreply, S};
handle_info(_, S) -> {noreply, S}.

%% ------------------------------------------------------------ borrowing

%% `{ok, Socket, reused | new}` or `{error, Reason}`.
checkout(Host, Port, ConnectTimeout) ->
    checkout(Host, Port, ConnectTimeout, any).

%% `fresh`: always a new connection (a retry after a reused one turned out
%% dead must not pick another idle one that may be just as stale).
checkout(Host, Port, ConnectTimeout, fresh) ->
    connect(Host, Port, ConnectTimeout);
checkout(Host, Port, ConnectTimeout, any) ->
    case take_idle({Host, Port}) of
        {ok, Socket} ->
            lease(Socket),
            edge_proxy_metrics:inc({pool, reuse}),
            {ok, Socket, reused};
        none ->
            connect(Host, Port, ConnectTimeout)
    end.

connect(Host, Port, Timeout) ->
    Addr = case inet:parse_address(binary_to_list(Host)) of
        {ok, Ip} -> Ip;
        {error, _} -> binary_to_list(Host)
    end,
    case gen_tcp:connect(Addr, Port, [binary, {active, false}, {packet, raw}, {nodelay, true}],
                         Timeout) of
        {ok, Socket} ->
            %% The pool owns it from the start (see the module doc).
            ok = gen_tcp:controlling_process(Socket, whereis(?MODULE)),
            lease(Socket),
            edge_proxy_metrics:inc({pool, connect}),
            {ok, Socket, new};
        {error, Reason} ->
            edge_proxy_metrics:inc({pool, connect_failed}),
            {error, Reason}
    end.

%% Hand a connection back for reuse (the response was read to its end and
%% the instance didn't ask to close).
checkin(Host, Port, Socket) ->
    unlease(Socket),
    HostPort = {Host, Port},
    case idle_count(Host, Port) >= ?MAX_IDLE_PER_TARGET of
        true -> gen_tcp:close(Socket);
        false ->
            _ = inet:setopts(Socket, [{active, false}, {packet, raw}]),
            Now = erlang:monotonic_time(millisecond),
            ets:insert(?IDLE, {{HostPort, -Now, make_ref()}, Socket}),
            edge_proxy_metrics:inc({pool, park})
    end,
    ok.

%% A connection that isn't going back (error, `Connection: close`, the
%% request was cut short).
discard(Socket) ->
    unlease(Socket),
    _ = gen_tcp:close(Socket),
    ok.

%% Closes every idle connection to a target - it left the routing table.
purge(Host, Port) ->
    HostPort = {Host, Port},
    Keys = ets:select(?IDLE, [{{{HostPort, '_', '_'} , '_'}, [], ['$_']}]),
    lists:foreach(fun({Key, Socket}) ->
        case ets:take(?IDLE, Key) of
            [_] -> gen_tcp:close(Socket);
            [] -> ok
        end
    end, Keys),
    ok.

idle_count(Host, Port) ->
    ets:select_count(?IDLE, [{{{{Host, Port}, '_', '_'}, '_'}, [], [true]}]).

%% -------------------------------------------------------------- inside

%% The newest idle connection that is still alive (newest first: stale
%% ones sink and age out).
take_idle(HostPort) ->
    take_idle(HostPort, ets:next(?IDLE, {HostPort, -(1 bsl 62), 0})).

take_idle(HostPort, {HostPort, _, _} = Key) ->
    Next = ets:next(?IDLE, Key),
    case ets:take(?IDLE, Key) of
        [{_, Socket}] ->
            case alive(Socket) of
                true -> {ok, Socket};
                false ->
                    gen_tcp:close(Socket),
                    edge_proxy_metrics:inc({pool, stale}),
                    take_idle(HostPort, Next)
            end;
        [] -> take_idle(HostPort, Next)   % someone else took it first
    end;
take_idle(_, _) ->
    none.

%% An idle socket has nothing to say. Closed means the instance hung up;
%% data means something is wrong with the stream. Either way: not for reuse.
alive(Socket) ->
    case gen_tcp:recv(Socket, 0, 0) of
        {error, timeout} -> true;
        _ -> false
    end.

lease(Socket) -> ets:insert(?LEASED, {Socket, self()}).
unlease(Socket) -> ets:delete(?LEASED, Socket).

sweep() ->
    Now = erlang:monotonic_time(millisecond),
    %% Idle too long.
    Expired = ets:select(?IDLE, [{{{'_', '$1', '_'}, '_'}, [{'>', {'-', Now, {'-', '$1'}}, ?IDLE_MS}],
                                  ['$_']}]),
    lists:foreach(fun({Key, Socket}) ->
        case ets:take(?IDLE, Key) of
            [_] -> gen_tcp:close(Socket), edge_proxy_metrics:inc({pool, expired});
            [] -> ok
        end
    end, Expired),
    %% Leased to a process that died without returning it.
    lists:foreach(fun({Socket, Pid}) ->
        case is_process_alive(Pid) of
            true -> ok;
            false ->
                ets:delete(?LEASED, Socket),
                gen_tcp:close(Socket),
                edge_proxy_metrics:inc({pool, orphaned})
        end
    end, ets:tab2list(?LEASED)).
