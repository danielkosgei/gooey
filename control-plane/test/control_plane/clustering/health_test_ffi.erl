%% A scripted set of connection states for `health_test`.
-module(health_test_ffi).
-export([set_statuses/1, statuses/0]).

set_statuses(Statuses) -> persistent_term:put(health_test_statuses, Statuses), nil.
statuses() -> persistent_term:get(health_test_statuses, []).
