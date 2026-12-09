%% The node the end-to-end test watches: what runs in a tenant's VM, minus
%% the VM. It starts the demo application (e2e_demo), the guest observe agent
%% the control plane samples (gooey_observe_agent, listening on
%% E2E_GUEST_PORT), and a line-protocol control port for the test
%% (E2E_CONTROL_PORT):
%%
%%   KILL <id>    kill the process e2e_<id>, as a crash would  -> OK <pid>
%%   STOP parked  supervisor:terminate_child (it is then down) -> OK
%%   START parked supervisor:restart_child                     -> OK <pid>
%%   PID <id>                                                  -> OK <pid>
%%
%% Prints READY when listening, and halts when its stdin closes (the test
%% runner going away).
-module(e2e_app_node).
-export([main/0]).

main() ->
    GuestPort = list_to_integer(os:getenv("E2E_GUEST_PORT")),
    ControlPort = list_to_integer(os:getenv("E2E_CONTROL_PORT")),
    ok = application:load(
           {application, demo,
            [{description, "end-to-end demo"}, {vsn, "1.0.0"},
             {modules, [e2e_demo, e2e_worker]}, {registered, []},
             {applications, [kernel, stdlib]}, {mod, {e2e_demo, []}}]}),
    ok = application:start(demo),
    {ok, _} = gooey_observe_agent:start(#{port => GuestPort, interval_ms => 5000}),
    {ok, Listen} = gen_tcp:listen(ControlPort, [binary, {packet, line}, {active, false},
                                                {reuseaddr, true}, {ip, {127, 0, 0, 1}}]),
    spawn(fun() -> accept(Listen) end),
    io:format("READY~n"),
    halt_on_eof().

halt_on_eof() ->
    case io:get_line(standard_io, "") of
        eof -> halt(0);
        {error, _} -> halt(0);
        _ -> halt_on_eof()
    end.

accept(Listen) ->
    {ok, Sock} = gen_tcp:accept(Listen),
    spawn(fun() -> serve(Sock) end),
    accept(Listen).

serve(Sock) ->
    case gen_tcp:recv(Sock, 0) of
        {ok, Line} ->
            ok = gen_tcp:send(Sock, [command(string:split(string:trim(Line), " ", all)), "\n"]),
            serve(Sock);
        {error, _} ->
            ok
    end.

command([<<"KILL">>, Id]) ->
    case whereis(name(Id)) of
        undefined -> <<"FAILED not running">>;
        Pid -> exit(Pid, kill), [<<"OK ">>, pid_to_list(Pid)]
    end;
command([<<"PID">>, Id]) ->
    case whereis(name(Id)) of
        undefined -> <<"FAILED not running">>;
        Pid -> [<<"OK ">>, pid_to_list(Pid)]
    end;
command([<<"STOP">>, <<"parked">>]) ->
    ok = supervisor:terminate_child(e2e_demo_sup, parked),
    <<"OK">>;
command([<<"START">>, <<"parked">>]) ->
    {ok, Pid} = supervisor:restart_child(e2e_demo_sup, parked),
    [<<"OK ">>, pid_to_list(Pid)];
command(_) ->
    <<"FAILED unknown command">>.

name(Id) ->
    binary_to_atom(<<"e2e_", Id/binary>>).
