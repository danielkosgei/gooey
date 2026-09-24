%% Test-only entry point: starts `pg` (the connection registry the
%% health gate reads), the connection supervisor, and the listener - the
%% fixture app has no `-boot`/OTP application wrapper, matching how a
%% real gleam erlang-shipment is started (`erl -pa ... -eval main:run()`).
%% Everything runs under one long-lived holder process rather than being
%% linked to the caller: an `-eval` expression's own process exits as
%% soon as it returns, which would take a linked supervisor down with it.
-module(ws_boot).
-export([start/1]).

start(Port) ->
    Parent = self(),
    spawn(fun() ->
        {ok, _} = pg:start_link(),
        {ok, _} = ws_sup:start_link(),
        {ok, _} = ws_server:start(Port),
        Parent ! ws_boot_ready,
        receive stop -> ok end
    end),
    receive ws_boot_ready -> ok after 5000 -> error(ws_boot_timeout) end.
