%% The fixture app's health contract with the upgrade gate
%% (`gooey_upgrade_gate`): `connections/0` names every long-lived
%% connection process (the gate compares counts before/after and
%% monitors these pids for abnormal exits), `check/0` is the
%% app-defined health probe. One scenario ships a variant of just this
%% module whose `check/0` fails, to prove the gate rolls back on an
%% unhealthy app even when no connection process ever crashes.
-module(ws_health).
-export([connections/0, check/0]).

connections() ->
    pg:get_members(ws_conns).

check() ->
    ok.
