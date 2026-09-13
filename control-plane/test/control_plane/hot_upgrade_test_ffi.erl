%% Test-only FFI for hot_upgrade_agent_test.gleam: spawning "the guest"
%% as a genuinely separate OS process (a real `erl` node, not something
%% running inside this test's own BEAM node - the whole point of the
%% test is proving a hot upgrade doesn't touch an unrelated process,
%% which is only meaningful if that process is verifiably not this
%% one) and a tiny raw-TCP client for both the guest agent's own wire
%% protocol and the test harness's debug protocol - both are
%% `{packet, line}`-framed replies to a single request, so one function
%% serves both.
-module(hot_upgrade_test_ffi).
-export([spawn_guest/4, stop_guest/1, tcp_request/3]).

spawn_guest(Cmd, Args, Cwd, Env) ->
    CmdStr = unicode:characters_to_list(Cmd),
    Exe = case os:find_executable(CmdStr) of
        false -> throw({executable_not_found, CmdStr});
        Path -> Path
    end,
    PortSettings = [
        {args, [unicode:characters_to_list(A) || A <- Args]},
        {cd, unicode:characters_to_list(Cwd)},
        {env, [{unicode:characters_to_list(K), unicode:characters_to_list(V)} || {K, V} <- Env]},
        exit_status,
        binary,
        stderr_to_stdout
    ],
    open_port({spawn_executable, Exe}, PortSettings).

%% `port_close/1` alone does *not* reliably kill the child OS process
%% (a well-known Erlang port pitfall - closing the port just closes the
%% pipes, and a process reading from a now-closed stdin doesn't
%% necessarily exit on its own) - this looks up the real OS pid first
%% and sends it a real SIGKILL, so a test that fails partway never
%% leaves an orphaned `erl` node running.
stop_guest(Port) ->
    OsPid = try erlang:port_info(Port, os_pid) of
        {os_pid, Pid} -> Pid;
        _ -> undefined
    catch
        _:_ -> undefined
    end,
    try port_close(Port) catch _:_ -> ok end,
    case OsPid of
        undefined -> ok;
        Pid2 -> os:cmd(kill_command(Pid2))
    end,
    ok.

%% This project's dev sandbox runs a native Windows Erlang/OTP install
%% (confirmed directly - `erlang:system_info(os_type)` reports
%% `{win32, nt}` here, not a WSL/Unix one), where `os:cmd/1` shells out
%% via `cmd.exe`, not `sh` - `kill` isn't a `cmd.exe` builtin or a
%% bundled Windows tool, `taskkill` is the real equivalent.
kill_command(Pid) ->
    case os:type() of
        {win32, _} -> "taskkill /F /PID " ++ integer_to_list(Pid);
        _ -> "kill -9 " ++ integer_to_list(Pid)
    end.

%% Sends `RequestBytes` as-is (header line plus, for the hot-upgrade
%% protocol, the raw package bytes right after it - TCP has no message
%% boundaries of its own, so concatenating on the sender's side and
%% relying on the *server's* own header-then-exact-length framing is
%% enough, no client-side framing needed) and reads exactly one
%% `\n`-terminated reply line back.
tcp_request(TcpPort, RequestBytes, TimeoutMs) ->
    case gen_tcp:connect({127, 0, 0, 1}, TcpPort, [binary, {active, false}, {packet, line}], TimeoutMs) of
        {ok, Sock} ->
            ok = gen_tcp:send(Sock, RequestBytes),
            Result = case gen_tcp:recv(Sock, 0, TimeoutMs) of
                {ok, Line} -> {ok, Line};
                {error, Reason} -> {error, format_reason(Reason)}
            end,
            gen_tcp:close(Sock),
            Result;
        {error, Reason} ->
            {error, format_reason(Reason)}
    end.

format_reason(Reason) ->
    unicode:characters_to_binary(io_lib:format("~p", [Reason])).
