%% The app's own health function, named in the gate config (`health`).
%% Healthy when the counter answers.
-module(rbapp_health).
-export([check/0]).

check() ->
    try rbapp_counter:get() of
        N when is_integer(N) -> ok
    catch
        Class:Reason -> {error, {counter_unavailable, Class, Reason}}
    end.
