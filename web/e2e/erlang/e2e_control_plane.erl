%% The control-plane side of the end-to-end test: the real observe/watch
%% actor and the real observe HTTP listener (API, WebSocket and the built web
%% UI), against the real database.
%%
%% One thing is a stand-in: node-agent, which is Linux-only and reaches a
%% guest through its VM's tap device. Its `GET /vms/:id/observe/sample` is
%% reproduced here the way node-agent does it (node-agent/src/observe.rs and
%% api.rs: `SAMPLE` to the guest agent's TCP port, the batch wrapped as JSON),
%% and the control plane reaches it with its own client
%% (node_agent_client.observe_sample), exactly as in production.
%%
%% Environment: E2E_VM (the VM id), E2E_GUEST_PORT, E2E_NODE_AGENT_PORT,
%% E2E_UI_PORT, E2E_WEB_ROOT, DATABASE_URL. Prints READY when serving; halts
%% when its stdin closes.
-module(e2e_control_plane).
-behaviour(cowboy_handler).
-export([main/0, init/2]).

main() ->
    Vm = list_to_binary(os:getenv("E2E_VM")),
    GuestPort = env_int("E2E_GUEST_PORT"),
    AgentPort = env_int("E2E_NODE_AGENT_PORT"),
    UiPort = env_int("E2E_UI_PORT"),
    WebRoot = list_to_binary(os:getenv("E2E_WEB_ROOT")),

    {ok, _} = application:ensure_all_started(pgo),
    {ok, _} = application:ensure_all_started(pog),
    {ok, _} = application:ensure_all_started(cowboy),
    {ok, _} = application:ensure_all_started([inets, ssl]),
    DbName = gleam@erlang@process:new_name(<<"e2e_db">>),
    {ok, {Db, _Pool}} = control_plane@persistence@db:start_stoppable(
                          control_plane@persistence@db:config_from_env(DbName)),

    Dispatch = cowboy_router:compile(
                 [{'_', [{"/vms/:vm/observe/sample", ?MODULE, GuestPort}]}]),
    {ok, _} = cowboy:start_clear(e2e_node_agent,
                                 [{ip, {127, 0, 0, 1}}, {port, AgentPort}],
                                 #{env => #{dispatch => Dispatch}}),

    Client = {client, <<"127.0.0.1">>, AgentPort, 10000},
    Target = {target, Vm, Client},
    Resolve = fun(Id) when Id =:= Vm -> {ok, Target};
                 (_) -> {error, nil}
              end,
    Stored = fun(Id) ->
                     case control_plane@observe@store:latest_body(Db, Id) of
                         {ok, Body} -> Body;
                         {error, _} -> none
                     end
             end,
    Deps = {deps, Resolve, fun control_plane@observe@watch:sample_over_http/1, Stored,
            1000, % watch.default_interval_ms
            5, % watch.default_duty_percent
            fun control_plane_observe_watch_ffi:deliver/2},
    {ok, {started, _, Watch}} = control_plane@observe@watch:start(
                                  gleam@erlang@process:new_name(<<"e2e_watch">>), Deps),

    %% What the collector would have written: so the VM is in the fleet the
    %% UI lists, and a stored snapshot is there to show first.
    {ok, Snap} = control_plane@observe@watch:sample_over_http(Target),
    {ok, nil} = control_plane@observe@store:write(Db, [{Vm, Snap}]),

    {ok, {_Owner, UiPort}} = control_plane@observe@http:listen(
                               Db, Watch, {config, <<"127.0.0.1">>, UiPort, {some, WebRoot}}),
    io:format("READY~n"),
    halt_on_eof().

halt_on_eof() ->
    case io:get_line(standard_io, "") of
        eof -> halt(0);
        {error, _} -> halt(0);
        _ -> halt_on_eof()
    end.

env_int(Name) ->
    list_to_integer(os:getenv(Name)).

%% The node-agent stand-in's one route.
init(Req0, GuestPort) ->
    Vm = cowboy_req:binding(vm, Req0),
    {Status, Body} = case sample(GuestPort) of
        {ok, Header, Snapshot} ->
            {200, [<<"{\"vm_id\":">>, json:encode(Vm),
                   <<",\"boot_ms\":">>, integer_to_binary(maps:get(boot, Header)),
                   <<",\"latest\":">>, integer_to_binary(maps:get(latest, Header)),
                   <<",\"oldest\":">>, integer_to_binary(maps:get(oldest, Header)),
                   <<",\"dropped\":">>, integer_to_binary(maps:get(dropped, Header)),
                   <<",\"skipped\":">>, integer_to_binary(maps:get(skipped, Header)),
                   <<",\"snapshots\":[">>, Snapshot, <<"]}">>]};
        {error, Reason} ->
            {502, [<<"{\"error\":">>, json:encode(Reason), <<"}">>]}
    end,
    Req = cowboy_req:reply(Status, #{<<"content-type">> => <<"application/json">>},
                           Body, Req0),
    {ok, Req, GuestPort}.

sample(GuestPort) ->
    case gen_tcp:connect({127, 0, 0, 1}, GuestPort,
                         [binary, {packet, line}, {active, false},
                          {buffer, 1 bsl 20}, {recbuf, 1 bsl 20}], 5000) of
        {ok, Sock} ->
            try
                ok = gen_tcp:send(Sock, <<"SAMPLE\n">>),
                {ok, HeaderLine} = gen_tcp:recv(Sock, 0, 30000),
                case string:trim(HeaderLine) of
                    <<"OK ", Fields/binary>> ->
                        Header = maps:from_list(
                                   [begin
                                        [K, V] = string:split(F, "="),
                                        {binary_to_atom(K), binary_to_integer(V)}
                                    end || F <- string:split(Fields, " ", all)]),
                        {ok, Line} = recv_line(Sock, <<>>),
                        {ok, Header, string:trim(Line, trailing, "\n")};
                    <<"FAILED ", Reason/binary>> ->
                        {error, Reason}
                end
            after
                gen_tcp:close(Sock)
            end;
        {error, Reason} ->
            {error, iolist_to_binary(io_lib:format("~p", [Reason]))}
    end.

%% {packet, line} hands a long line over in pieces of the buffer's size.
recv_line(Sock, Acc) ->
    {ok, Part} = gen_tcp:recv(Sock, 0, 30000),
    Line = <<Acc/binary, Part/binary>>,
    case binary:last(Line) of
        $\n -> {ok, Line};
        _ -> recv_line(Sock, Line)
    end.
