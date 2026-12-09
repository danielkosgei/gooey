%% The HTTP listener for the observability query API (observe/query), and the
%% server-sent event stream of new snapshots that cowboy runs for it.
%%
%% The listener is owned by a process of its own, linked to whoever starts it
%% (the supervised actor in observe/http): when that process goes, the process
%% stops the listener, so a restart of the actor does not leave a second one
%% behind. Routing and replies are in Gleam (`observe/query`); only the
%% streaming lives here, since a stream must keep a connection process busy.

-module(control_plane_observe_http).
-behaviour(cowboy_handler).

-export([start/3, init/2]).

%% A stream ends after this long, and the client reconnects with the id of the
%% last event it had (EventSource does this itself).
-define(STREAM_LIFETIME_MS, 900000).
%% How often the stream looks for new snapshots.
-define(STREAM_POLL_MS, 2000).
%% A comment line this often, so an idle stream is not mistaken for a dead one.
-define(KEEPALIVE_MS, 15000).

%% Starts the listener on `Ip` (a string such as "127.0.0.1") and `Port` (0
%% for an ephemeral one), serving the queries against the database connection
%% `Db`. Returns `{ok, {Owner, BoundPort}}` or `{error, Reason}` with Reason a
%% binary. Stop the listener by stopping Owner.
start(Ip, Port, Db) ->
    Parent = self(),
    spawn_link(fun() -> own(Parent, Ip, Port, Db) end),
    receive
        {observe_http_started, Result} -> Result
    after 10000 ->
        {error, <<"timed out starting the observability listener">>}
    end.

own(Parent, Ip, Port, Db) ->
    process_flag(trap_exit, true),
    %% A unique ref per listener, so one that is stopping cannot clash with
    %% the next one started.
    Ref = {?MODULE, erlang:unique_integer([positive])},
    Started = try
        {ok, _} = application:ensure_all_started(cowboy),
        {ok, Address} = inet:parse_address(binary_to_list(Ip)),
        Dispatch = cowboy_router:compile([{'_', [{'_', ?MODULE, Db}]}]),
        cowboy:start_clear(Ref, [{ip, Address}, {port, Port}],
                           #{env => #{dispatch => Dispatch}})
    catch
        Class:Reason:_ ->
            {error, iolist_to_binary(io_lib:format("~p:~p", [Class, Reason]))}
    end,
    case Started of
        {ok, _} ->
            Parent ! {observe_http_started,
                      {ok, {self(), ranch:get_port(Ref)}}},
            wait_for_owner(Ref),
            ok;
        {error, StartError} ->
            Parent ! {observe_http_started, {error, format_reason(StartError)}},
            ok
    end.

wait_for_owner(Ref) ->
    receive
        {'EXIT', _From, _Reason} ->
            _ = cowboy:stop_listener(Ref),
            ok
    end.

format_reason(Reason) when is_binary(Reason) -> Reason;
format_reason(Reason) -> iolist_to_binary(io_lib:format("~p", [Reason])).

init(Req0, Db) ->
    Method = cowboy_req:method(Req0),
    Segments = binary:split(cowboy_req:path(Req0), <<"/">>, [global, trim_all]),
    case {Method, Segments} of
        {<<"GET">>, [<<"observe">>, <<"vms">>, Vm, <<"events">>]} ->
            events(Req0, Db, Vm);
        _ ->
            Query = [{Key, query_value(Value)} || {Key, Value} <- cowboy_req:parse_qs(Req0)],
            Now = erlang:system_time(millisecond),
            {response, Status, Body} =
                'control_plane@observe@query':handle(Db, Method, Segments, Query, Now),
            Req = cowboy_req:reply(Status,
                                   #{<<"content-type">> => <<"application/json">>,
                                     <<"cache-control">> => <<"no-store">>},
                                   Body, Req0),
            {ok, Req, Db}
    end.

query_value(true) -> <<>>;
query_value(Value) -> Value.

%% The stream for one VM, from the `Last-Event-ID` the client sent (or the
%% newest snapshot, when it sent none).
events(Req0, Db, Vm) ->
    case 'control_plane@observe@query':valid_vm_id(Vm) of
        false ->
            Req = cowboy_req:reply(400, #{<<"content-type">> => <<"application/json">>},
                                   <<"{\"error\":\"not a VM id\"}">>, Req0),
            {ok, Req, Db};
        true ->
            LastEventId = case cowboy_req:header(<<"last-event-id">>, Req0) of
                undefined -> {error, nil};
                Id -> {ok, Id}
            end,
            case 'control_plane@observe@query':events_start(Db, Vm, LastEventId) of
                {error, nil} ->
                    Req = cowboy_req:reply(503, #{<<"content-type">> => <<"application/json">>},
                                           <<"{\"error\":\"the observability store is unavailable; try again\"}">>,
                                           Req0),
                    {ok, Req, Db};
                {ok, Cursor} ->
                    Req = cowboy_req:stream_reply(200,
                                                  #{<<"content-type">> => <<"text/event-stream">>,
                                                    <<"cache-control">> => <<"no-cache">>},
                                                  Req0),
                    Deadline = erlang:monotonic_time(millisecond) + ?STREAM_LIFETIME_MS,
                    stream(Req, Db, Vm, Cursor, Deadline, erlang:monotonic_time(millisecond)),
                    {ok, Req, Db}
            end
    end.

stream(Req, Db, Vm, Cursor, Deadline, LastWrite) ->
    Now = erlang:monotonic_time(millisecond),
    case Now >= Deadline of
        true ->
            _ = cowboy_req:stream_body(<<>>, fin, Req),
            ok;
        false ->
            case 'control_plane@observe@query':events_step(Db, Vm, Cursor) of
                {error, nil} ->
                    _ = cowboy_req:stream_body(<<>>, fin, Req),
                    ok;
                {ok, {NextCursor, []}} ->
                    case Now - LastWrite >= ?KEEPALIVE_MS of
                        true ->
                            case cowboy_req:stream_body(<<": keepalive\n\n">>, nofin, Req) of
                                ok ->
                                    timer:sleep(?STREAM_POLL_MS),
                                    stream(Req, Db, Vm, NextCursor, Deadline, Now);
                                _ -> ok
                            end;
                        false ->
                            timer:sleep(?STREAM_POLL_MS),
                            stream(Req, Db, Vm, NextCursor, Deadline, LastWrite)
                    end;
                {ok, {NextCursor, Bodies}} ->
                    Frames = [frame(Body) || Body <- Bodies],
                    case cowboy_req:stream_body(Frames, nofin, Req) of
                        ok ->
                            timer:sleep(?STREAM_POLL_MS),
                            stream(Req, Db, Vm, NextCursor, Deadline,
                                   erlang:monotonic_time(millisecond));
                        _ -> ok
                    end
            end
    end.

%% One snapshot as an event: its id is `boot.seq`, which is what the client
%% sends back as Last-Event-ID.
frame({body, BootMs, Seq, Json}) ->
    [<<"id: ">>, integer_to_binary(BootMs), <<".">>, integer_to_binary(Seq),
     <<"\nevent: snapshot\ndata: ">>, Json, <<"\n\n">>].
