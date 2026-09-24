%% Test control port for the rollback fixture: one line in, one line out.
%% Started from the node's `-eval`, outside the application, so neither
%% an upgrade nor a rollback touches it (never listed in the app's
%% `.app` modules for upgrade purposes - it's identical in every version).
%%
%%   BUMP      -> <n>                  counter incremented
%%   GET       -> <n>
%%   VSN       -> <code tag>/<state vsn>   e.g. v1/1
%%   HEALTH    -> ok | error:<reason>
%%   APP       -> running | stopped    is rbapp in which_applications()
%%   RELEASES  -> <vsn>:<status>,...   release_handler:which_releases()
-module(rbapp_ctl).
-export([start/1]).

start(Port) ->
    Parent = self(),
    Pid = spawn(fun() ->
        {ok, L} = gen_tcp:listen(Port, [binary, {packet, line}, {active, false}, {reuseaddr, true}]),
        Parent ! {rbapp_ctl, listening},
        accept(L)
    end),
    receive {rbapp_ctl, listening} -> {ok, Pid} after 5000 -> {error, timeout} end.

accept(L) ->
    {ok, S} = gen_tcp:accept(L),
    spawn(fun() -> serve(S) end),
    accept(L).

serve(S) ->
    case gen_tcp:recv(S, 0) of
        {ok, Line} ->
            Reply = try handle(string:trim(Line)) catch C:R -> io_lib:format("error:~p:~p", [C, R]) end,
            gen_tcp:send(S, [Reply, "\n"]),
            serve(S);
        {error, _} -> ok
    end.

handle(<<"BUMP">>) -> integer_to_list(rbapp_counter:bump());
handle(<<"GET">>) -> integer_to_list(rbapp_counter:get());
handle(<<"VSN">>) ->
    {code, Tag, state, V} = rbapp_counter:vsn(),
    io_lib:format("~s/~p", [Tag, V]);
handle(<<"HEALTH">>) ->
    Self = self(),
    Ref = make_ref(),
    {Pid, MRef} = spawn_monitor(fun() -> Self ! {Ref, rbapp_health:check()} end),
    receive
        {Ref, ok} -> demonitor(MRef, [flush]), "ok";
        {Ref, Other} -> demonitor(MRef, [flush]), io_lib:format("error:~p", [Other]);
        {'DOWN', MRef, _, _, Why} -> io_lib:format("error:~p", [Why])
    after 2000 -> exit(Pid, kill), "error:timeout"
    end;
handle(<<"APP">>) ->
    case lists:keymember(rbapp, 1, application:which_applications()) of
        true -> "running";
        false -> "stopped"
    end;
handle(<<"RELEASES">>) ->
    case whereis(release_handler) of
        undefined -> "none";
        _ ->
            string:join([io_lib:format("~s:~s", [V, S]) || {_, V, _, S} <- release_handler:which_releases()], ",")
    end.
