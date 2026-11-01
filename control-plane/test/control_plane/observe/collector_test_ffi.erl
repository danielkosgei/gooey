%% Shared mutable state for collector_test: the fake nodes, and the requests
%% made of them. The collector polls from processes of its own, so the test
%% cannot hand them values directly.
-module(collector_test_ffi).
-export([put/2, get/1, reset/0, log_request/1, requests/0, now_ms/0]).

put(Key, Value) ->
    persistent_term:put({collector_test, Key}, Value),
    nil.

get(Key) ->
    try {ok, persistent_term:get({collector_test, Key})}
    catch error:badarg -> {error, nil}
    end.

reset() ->
    [persistent_term:erase(K)
     || {K, _} <- persistent_term:get(),
        is_tuple(K), tuple_size(K) =:= 2, element(1, K) =:= collector_test],
    nil.

log_request(Request) ->
    Old = persistent_term:get({collector_test, requests}, []),
    persistent_term:put({collector_test, requests}, [Request | Old]),
    nil.

requests() ->
    lists:reverse(persistent_term:get({collector_test, requests}, [])).

now_ms() ->
    erlang:monotonic_time(millisecond).
