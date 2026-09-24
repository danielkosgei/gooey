%% The fixture app's listener: accepts TCP connections, performs the
%% WebSocket handshake, and hands each connection's socket to a
%% supervised `ws_conn` gen_server - the long-lived, stateful,
%% connection-holding process the whole connection-draining test
%% harness exists to keep alive through a hot upgrade. Deliberately
%% never changes across fixture versions: only `ws_conn` (and, for one
%% scenario, `ws_health`) does, so a diff between any two versions
%% names exactly the module under test.
-module(ws_server).
-export([start/1]).

start(Port) ->
    {ok, Listen} = gen_tcp:listen(Port, [binary, {active, false}, {reuseaddr, true}, {backlog, 1024}]),
    Pid = spawn(fun() -> accept_loop(Listen) end),
    ok = gen_tcp:controlling_process(Listen, Pid),
    {ok, Pid}.

accept_loop(Listen) ->
    case gen_tcp:accept(Listen) of
        {ok, Sock} ->
            %% Handshake in its own short-lived process so one slow
            %% client never blocks new accepts - which means handing that
            %% process ownership of the socket first (only the owner may
            %% later pass it on to the connection process).
            Handler = spawn(fun() -> receive {take, S} -> handshake_and_serve(S) end end),
            ok = gen_tcp:controlling_process(Sock, Handler),
            Handler ! {take, Sock},
            accept_loop(Listen);
        {error, closed} ->
            ok;
        {error, _} ->
            accept_loop(Listen)
    end.

handshake_and_serve(Sock) ->
    case read_request(Sock, <<>>) of
        {ok, Request} ->
            case websocket_key(Request) of
                {ok, Key} ->
                    Accept = ws_frame:accept_key(Key),
                    Response = [
                        "HTTP/1.1 101 Switching Protocols\r\n",
                        "Upgrade: websocket\r\n",
                        "Connection: Upgrade\r\n",
                        "Sec-WebSocket-Accept: ", Accept, "\r\n\r\n"
                    ],
                    ok = gen_tcp:send(Sock, Response),
                    {ok, Pid} = ws_sup:start_conn(Sock),
                    ok = gen_tcp:controlling_process(Sock, Pid),
                    ws_conn:go(Pid);
                error ->
                    gen_tcp:close(Sock)
            end;
        error ->
            gen_tcp:close(Sock)
    end.

read_request(Sock, Acc) ->
    case binary:match(Acc, <<"\r\n\r\n">>) of
        nomatch ->
            case gen_tcp:recv(Sock, 0, 5000) of
                {ok, Data} -> read_request(Sock, <<Acc/binary, Data/binary>>);
                {error, _} -> error
            end;
        _ ->
            {ok, Acc}
    end.

websocket_key(Request) ->
    Lines = binary:split(Request, <<"\r\n">>, [global]),
    Keys = [string:trim(V) || L <- Lines,
            [K, V] <- [binary:split(L, <<":">>)],
            string:lowercase(K) =:= <<"sec-websocket-key">>],
    case Keys of
        [Key | _] -> {ok, Key};
        [] -> error
    end.
