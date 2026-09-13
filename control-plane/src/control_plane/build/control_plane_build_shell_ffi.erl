%% FFI backing for control_plane/build/shell.gleam. Deliberately thin -
%% no policy about which commands are safe to run, or what a given exit
%% code means, lives here; that's the Gleam side's job.
%%
%% Uses open_port({spawn_executable, ...}), not os:cmd/1 or
%% {spawn, ...}: spawn_executable takes Args as a separate list rather
%% than folding them into a single shell command string, so there is no
%% shell-injection surface from anything the caller passes as an
%% argument, no matter what characters it contains.
-module(control_plane_build_shell_ffi).
-export([run/5]).

%% {ok, {ExitCode :: integer(), Output :: binary()}}
%%   | {error, {<<"not_found">>, binary()}}
%%   | {error, {<<"timeout">>, Output :: binary()}}
run(Cmd, Args, Cwd, EnvPairs, TimeoutMs) ->
    CmdList = unicode:characters_to_list(Cmd),
    case os:find_executable(CmdList) of
        false ->
            {error, {<<"not_found">>,
                     unicode:characters_to_binary(
                       io_lib:format("executable not found on PATH: ~s", [CmdList]))}};
        ExecutablePath ->
            PortOpts = [exit_status, binary, stderr_to_stdout, use_stdio,
                        {args, [unicode:characters_to_list(A) || A <- Args]}]
                ++ cwd_opt(Cwd)
                ++ env_opt(EnvPairs),
            Port = open_port({spawn_executable, ExecutablePath}, PortOpts),
            TimerRef = start_timer(TimeoutMs),
            collect(Port, TimerRef, <<>>)
    end.

%% erlang:port_close/1 alone does NOT kill the underlying OS process for
%% a spawn_executable port - it only detaches Erlang's side, so a timed-
%% out process (e.g. `docker run` still building) would otherwise keep
%% running as an orphan indefinitely, defeating the whole point of a
%% timeout on a hostile-code sandbox. Killing the tracked os_pid
%% directly is the documented way to actually end it.
kill_os_process(Port) ->
    case erlang:port_info(Port, os_pid) of
        {os_pid, Pid} -> os:cmd("kill -9 " ++ integer_to_list(Pid));
        undefined -> ok
    end.

cwd_opt(none) -> [];
cwd_opt({some, Cwd}) -> [{cd, unicode:characters_to_list(Cwd)}].

env_opt([]) -> [];
env_opt(Pairs) ->
    [{env, [{unicode:characters_to_list(K), unicode:characters_to_list(V)}
            || {K, V} <- Pairs]}].

start_timer(none) -> none;
start_timer({some, Ms}) -> erlang:send_after(Ms, self(), build_shell_ffi_timeout).

cancel_timer(none) -> ok;
cancel_timer(Ref) -> erlang:cancel_timer(Ref), ok.

collect(Port, TimerRef, Acc) ->
    receive
        {Port, {data, Data}} ->
            collect(Port, TimerRef, <<Acc/binary, Data/binary>>);
        {Port, {exit_status, Status}} ->
            cancel_timer(TimerRef),
            {ok, {Status, Acc}};
        build_shell_ffi_timeout ->
            kill_os_process(Port),
            try erlang:port_close(Port) catch _:_ -> ok end,
            {error, {<<"timeout">>, Acc}}
    end.
