%% v2, broken: nothing crashes, but the app's own health function reports
%% the new release unhealthy.
-module(rbapp_health).
-export([check/0]).

check() -> {error, fault_injected_unhealthy}.
