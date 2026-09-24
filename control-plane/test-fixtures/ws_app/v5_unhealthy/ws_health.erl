%% Same as common/ws_health.erl except the app-defined health probe
%% now reports failure - an upgrade whose code loads fine and crashes
%% nothing, but whose app-level health endpoint says it's broken.
-module(ws_health).
-export([connections/0, check/0]).

connections() ->
    pg:get_members(ws_conns).

check() ->
    {error, simulated_unhealthy_after_upgrade}.
