%% The automatic-rollback fixture (see hot_upgrade_rollback_test): a real
%% OTP application - started with `application:ensure_all_started(rbapp)`,
%% so it shows up in `application:which_applications()` and its
%% processes are under `release_handler`'s supervised-process handling,
%% like a Gleam app with an application start module.
-module(rbapp_app).
-behaviour(application).
-export([start/2, stop/1]).

start(_Type, _Args) -> rbapp_sup:start_link().

stop(_State) -> ok.
