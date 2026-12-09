%% Support for scripts/bench_observe_query.sh, nothing else.
%%
%% `template/1` writes one snapshot body as the guest observe agent would
%% produce it: this node's sampler, stamped the way gooey_observe_agent stamps
%% it. The node is padded with idle processes first (BENCH_TEMPLATE_PROCS,
%% 2000 by default) so the body is a realistic size, not a near-empty one.
%% The benchmark copies that body for every simulated VM.
%%
%% `main/0` serves the query API (observe/http) on 127.0.0.1:$BENCH_PORT
%% (4700 by default) over the database in DATABASE_URL. It exits when the file
%% named by BENCH_STOP_FILE exists, which is how the script stops it (killing
%% erl.exe on Windows would leave the child behind).
%%
%% `http_get/0` and `sse/0` are the load client. Requests are timed here rather
%% than by curl: on Windows, starting a shell and a curl per request costs
%% more than the request, and loads the same CPUs the server runs on, which
%% showed up as tail latency that was the client's own. Both send
%% BENCH_REQUESTS requests, BENCH_CONC at a time, each for a random one of
%% BENCH_VMS VMs, and print one line per request: `BENCH_NAME <status> <s>`.
%%
%% * `http_get/0`: GET /BENCH_PATH (`{vm}` replaced), timed from connecting to
%%   the last byte of the reply. BENCH_PATH has no leading slash: Git Bash would
%%   take one for a POSIX path and rewrite it into a Windows one.
%% * `sse/0`: the event stream, with `Last-Event-ID: BENCH_LAST_ID`, timed from
%%   connecting to having the first whole event.
-module(bench_observe_query_serve).
-export([template/1, main/0, http_get/0, sse/0]).

template(Path) ->
    Procs = [spawn(fun() -> receive stop -> ok end end)
             || _ <- lists:seq(1, env_int("BENCH_TEMPLATE_PROCS", 2000))],
    timer:sleep(200),
    Opts = gooey_observe:normalize_opts(#{}),
    {Snap, _State} = gooey_observe:sample(Opts, gooey_observe:new_state()),
    Stamped = Snap#{seq => 1,
                    boot_ms => 1,
                    interval_ms_configured => 5000,
                    interval_ms_effective => 5000,
                    dropped_total => 0,
                    skipped_ticks_total => 0},
    ok = file:write_file(Path, json:encode(Stamped)),
    [P ! stop || P <- Procs],
    ok.

main() ->
    {ok, _} = application:ensure_all_started(pgo),
    {ok, _} = application:ensure_all_started(pog),
    Name = gleam@erlang@process:new_name(<<"bench_observe_query_db">>),
    Config = control_plane@persistence@db:config_from_env(Name),
    {ok, {Conn, _Pool}} = control_plane@persistence@db:start_stoppable(Config),
    Port = env_int("BENCH_PORT", 4700),
    {ok, {_Owner, Port}} =
        control_plane@observe@http:listen(Conn, gleam@erlang@process:new_subject(),
                                             {config, <<"127.0.0.1">>, Port, none}),
    io:format("observe query API on 127.0.0.1:~p~n", [Port]),
    wait_for_stop(os:getenv("BENCH_STOP_FILE")).

http_get() ->
    Path = os:getenv("BENCH_PATH"),
    load(fun(Port, Vm) ->
                 Request = ["GET /", string:replace(Path, "{vm}", Vm, all), " HTTP/1.1\r\n",
                            "Host: 127.0.0.1\r\nConnection: close\r\n\r\n"],
                 time_request(Port, Request, fun read_reply/3)
         end).

sse() ->
    LastId = os:getenv("BENCH_LAST_ID"),
    load(fun(Port, Vm) ->
                 Request = ["GET /observe/vms/", Vm, "/events HTTP/1.1\r\n",
                            "Host: 127.0.0.1\r\nAccept: text/event-stream\r\n",
                            "Last-Event-ID: ", LastId, "\r\n\r\n"],
                 time_request(Port, Request, fun read_event/3)
         end).

%% Runs `One(Port, Vm)` BENCH_REQUESTS times, BENCH_CONC at a time, and prints
%% what each returned.
load(One) ->
    Name = os:getenv("BENCH_NAME"),
    Port = env_int("BENCH_PORT", 4700),
    Vms = env_int("BENCH_VMS", 50),
    Requests = env_int("BENCH_REQUESTS", 200),
    Conc = env_int("BENCH_CONC", 1),
    Self = self(),
    Shares = [Requests div Conc + case I =< Requests rem Conc of true -> 1; false -> 0 end
              || I <- lists:seq(1, Conc)],
    Workers = [spawn_link(fun() ->
                                  Times = [One(Port, lists:flatten(io_lib:format("vm-~3..0B",
                                                                                 [rand:uniform(Vms)])))
                                           || _ <- lists:seq(1, N)],
                                  Self ! {times, self(), Times}
                          end)
               || N <- Shares],
    Results = lists:append([receive {times, W, Times} -> Times end || W <- Workers]),
    [io:format("~s ~s ~.6f~n", [Name, Status, Seconds]) || {Status, Seconds} <- Results],
    ok.

%% Connects, sends `Request`, and reads with `Read` until it says the reply is
%% complete. Returns the status (or "000" on a timeout) and the seconds taken.
time_request(Port, Request, Read) ->
    T0 = erlang:monotonic_time(microsecond),
    {ok, Sock} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}]),
    ok = gen_tcp:send(Sock, Request),
    Result = case Read(Sock, <<>>, T0 + 5000000) of
                 {ok, Buf} -> {status(Buf), (erlang:monotonic_time(microsecond) - T0) / 1000000};
                 timeout -> {"000", 5.0}
             end,
    gen_tcp:close(Sock),
    Result.

status(<<"HTTP/1.1 ", Code:3/binary, _/binary>>) -> binary_to_list(Code);
status(_) -> "000".

%% Reads a `Connection: close` reply: until the server closes.
read_reply(Sock, Buf, Deadline) ->
    Left = (Deadline - erlang:monotonic_time(microsecond)) div 1000,
    case Left > 0 andalso gen_tcp:recv(Sock, 0, Left) of
        {ok, More} -> read_reply(Sock, <<Buf/binary, More/binary>>, Deadline);
        {error, closed} -> {ok, Buf};
        _ -> timeout
    end.

%% Reads until the buffer holds a whole event: a `data: ` line and the blank
%% line that ends it.
read_event(Sock, Buf, Deadline) ->
    case binary:match(Buf, <<"data: ">>) of
        {Start, _} ->
            case binary:match(Buf, <<"\n\n">>, [{scope, {Start, byte_size(Buf) - Start}}]) of
                {_, _} -> {ok, Buf};
                nomatch -> read_more(Sock, Buf, Deadline)
            end;
        nomatch -> read_more(Sock, Buf, Deadline)
    end.

read_more(Sock, Buf, Deadline) ->
    Left = (Deadline - erlang:monotonic_time(microsecond)) div 1000,
    case Left > 0 andalso gen_tcp:recv(Sock, 0, Left) of
        {ok, More} -> read_event(Sock, <<Buf/binary, More/binary>>, Deadline);
        _ -> timeout
    end.

wait_for_stop(StopFile) ->
    case filelib:is_file(StopFile) of
        true -> halt(0);
        false -> timer:sleep(200), wait_for_stop(StopFile)
    end.

env_int(Name, Default) ->
    case os:getenv(Name) of
        false -> Default;
        Value -> list_to_integer(Value)
    end.
