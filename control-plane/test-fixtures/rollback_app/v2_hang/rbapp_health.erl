%% v2, broken: the app hangs - its health function never returns, so every
%% health probe times out.
-module(rbapp_health).
-export([check/0]).

check() ->
    receive never_sent -> ok end.
