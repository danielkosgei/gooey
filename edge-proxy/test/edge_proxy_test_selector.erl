%% A selection policy for tests: always the last ready target - to show the
%% policy is swappable without touching the request path.
-module(edge_proxy_test_selector).

-export([pick/3]).

pick(_Key, Targets, _Ctx) ->
    case edge_proxy_select:ready(Targets) of
        [] -> {error, no_ready};
        Ready -> {ok, lists:last(Ready)}
    end.
