%% A scriptable stand-in for node-agent's HTTP API, for the hot-rollout
%% state machine's tests (`hot_rollout_test`): each route answers from a
%% queue of canned responses (the last one repeats), every request is
%% recorded, and anything unscripted is a 404. Real HTTP over a real
%% socket, so the tests exercise the actual `node_agent_client`.
-module(fake_node_agent).
-export([start/0, script/4, requests/1, stop/1]).

%% -> {Port, Handle}
start() ->
    Table = ets:new(fake_node_agent, [public, bag]),
    Routes = ets:new(fake_node_agent_routes, [public, set]),
    {ok, Listen} = gen_tcp:listen(0, [binary, {active, false}, {reuseaddr, true}, {packet, raw}]),
    {ok, Port} = inet:port(Listen),
    Pid = spawn(fun() -> accept(Listen, Table, Routes) end),
    ok = gen_tcp:controlling_process(Listen, Pid),
    {Port, {Pid, Table, Routes}}.

%% Queues `Responses` ([{Status, Body}]) for `Method` + `Path`.
script({_Pid, _Table, Routes}, Method, Path, Responses) ->
    ets:insert(Routes, {{string:uppercase(Method), Path}, Responses}),
    nil.

%% -> [{Method, Path, Body}], oldest first.
requests({_Pid, Table, _Routes}) ->
    [{M, P, B} || {request, _Seq, M, P, B} <- lists:keysort(2, ets:lookup(Table, request))].

stop({Pid, _Table, _Routes}) ->
    exit(Pid, kill),
    nil.

accept(Listen, Table, Routes) ->
    case gen_tcp:accept(Listen) of
        {ok, Sock} ->
            handle(Sock, Table, Routes),
            accept(Listen, Table, Routes);
        {error, _} -> ok
    end.

handle(Sock, Table, Routes) ->
    case read_request(Sock, <<>>) of
        {ok, Method, Path, Body} ->
            ets:insert(Table, {request, erlang:unique_integer([monotonic]), Method, Path, Body}),
            {Status, RespBody} = next_response(Routes, {Method, Path}),
            gen_tcp:send(Sock, [
                "HTTP/1.1 ", integer_to_list(Status), " X\r\n",
                "content-type: application/json\r\n",
                "content-length: ", integer_to_list(byte_size(RespBody)), "\r\n",
                "connection: close\r\n\r\n", RespBody
            ]);
        _ -> ok
    end,
    gen_tcp:close(Sock).

next_response(Routes, Key) ->
    case ets:lookup(Routes, Key) of
        [{Key, [Only]}] -> Only;
        [{Key, [Next | Rest]}] -> ets:insert(Routes, {Key, Rest}), Next;
        _ -> {404, <<"{\"error\":\"not found\"}">>}
    end.

read_request(Sock, Acc) ->
    case binary:split(Acc, <<"\r\n\r\n">>) of
        [Head, Rest] ->
            [RequestLine | Headers] = binary:split(Head, <<"\r\n">>, [global]),
            [Method, Path | _] = binary:split(RequestLine, <<" ">>, [global]),
            Len = content_length(Headers),
            Body = read_body(Sock, Rest, Len),
            {ok, Method, Path, Body};
        [_] ->
            case gen_tcp:recv(Sock, 0, 5000) of
                {ok, More} -> read_request(Sock, <<Acc/binary, More/binary>>);
                Error -> Error
            end
    end.

content_length(Headers) ->
    lists:foldl(fun(H, N) ->
        case binary:split(H, <<":">>) of
            [K, V] ->
                case string:lowercase(string:trim(K)) of
                    <<"content-length">> -> binary_to_integer(string:trim(V));
                    _ -> N
                end;
            _ -> N
        end
    end, 0, Headers).

read_body(_Sock, Got, Len) when byte_size(Got) >= Len -> binary:part(Got, 0, Len);
read_body(Sock, Got, Len) ->
    {ok, More} = gen_tcp:recv(Sock, 0, 5000),
    read_body(Sock, <<Got/binary, More/binary>>, Len).
