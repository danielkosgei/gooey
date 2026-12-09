%% Raw HTTP/1.1 over a socket, for observe_http_test: the test needs to see the
%% bytes exactly as they arrive, including a stream that is still open.
-module(observe_http_test_ffi).
-export([request/2, read_for/3]).

%% Sends `Request`, reads until the server closes the connection, and returns
%% everything it sent.
request(Port, Request) ->
    {ok, Sock} = gen_tcp:connect("127.0.0.1", Port, [binary, {active, false}]),
    ok = gen_tcp:send(Sock, Request),
    Data = recv_until_closed(Sock, <<>>),
    gen_tcp:close(Sock),
    Data.

recv_until_closed(Sock, Acc) ->
    case gen_tcp:recv(Sock, 0, 5000) of
        {ok, Chunk} -> recv_until_closed(Sock, <<Acc/binary, Chunk/binary>>);
        {error, _} -> Acc
    end.

%% Sends `Request`, then reads for `Millis` and returns what arrived, whether
%% or not the server has finished.
read_for(Port, Request, Millis) ->
    {ok, Sock} = gen_tcp:connect("127.0.0.1", Port, [binary, {active, false}]),
    ok = gen_tcp:send(Sock, Request),
    Deadline = erlang:monotonic_time(millisecond) + Millis,
    Data = read_until(Sock, Deadline, <<>>),
    gen_tcp:close(Sock),
    Data.

read_until(Sock, Deadline, Acc) ->
    Left = Deadline - erlang:monotonic_time(millisecond),
    case Left =< 0 of
        true -> Acc;
        false ->
            case gen_tcp:recv(Sock, 0, Left) of
                {ok, Chunk} -> read_until(Sock, Deadline, <<Acc/binary, Chunk/binary>>);
                {error, _} -> Acc
            end
    end.
