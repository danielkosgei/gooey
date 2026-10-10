%% v2, broken: the upgrade loads and migrates cleanly, then starts a new
%% worker (under its own supervisor) that crashes shortly after every
%% start - a crash loop until that supervisor exceeds its restart
%% intensity and gives up. The counter itself is fine, so its state must
%% come back intact after the rollback.
-module(rbapp_counter).
-behaviour(gen_server).
-export([start_link/0, bump/0, get/0, vsn/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, code_change/3]).

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

bump() -> gen_server:call(?MODULE, bump).
get() -> gen_server:call(?MODULE, get).
vsn() -> gen_server:call(?MODULE, vsn).

init([]) -> {ok, {state, 2, 0, <<"default">>}}.

handle_call(bump, _From, S) ->
    N = element(3, S) + 1,
    {reply, N, setelement(3, S, N)};
handle_call(get, _From, S) -> {reply, element(3, S), S};
handle_call(vsn, _From, S) -> {reply, {code, v2, state, element(2, S)}, S}.

handle_cast(_Msg, S) -> {noreply, S}.
handle_info(_Msg, S) -> {noreply, S}.

%% Rolled back: OTP calls this in *this* (newer) code, before v1 is
%% loaded back - convert to v1's `{state, 1, Count}`.
code_change({down, _}, {state, 2, Count, _Label}, _Extra) -> {ok, {state, 1, Count}};
code_change(_Vsn, {state, 1, Count}, _Extra) ->
    %% The top supervisor is suspended while this runs - start the new
    %% subtree from outside, once the upgrade has resumed everything.
    spawn(fun() ->
        timer:sleep(300),
        supervisor:start_child(rbapp_sup, #{
            id => rbapp_flaky_sup,
            start => {rbapp_flaky_sup, start_link, []},
            restart => temporary,
            type => supervisor,
            modules => [rbapp_flaky_sup]
        })
    end),
    {ok, {state, 2, Count, <<"default">>}};
code_change(_Vsn, S, _Extra) -> {ok, S}.
