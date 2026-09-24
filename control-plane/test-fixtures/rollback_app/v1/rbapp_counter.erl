%% v1: the long-lived process whose state must survive an upgrade and a
%% rollback. Append-only versioned state (see
%% docs/hot-upgrade-app-authors.md): `{state, Vsn, Count}`.
-module(rbapp_counter).
-behaviour(gen_server).
-export([start_link/0, bump/0, get/0, vsn/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, code_change/3]).

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

bump() -> gen_server:call(?MODULE, bump).
get() -> gen_server:call(?MODULE, get).
vsn() -> gen_server:call(?MODULE, vsn).

init([]) -> {ok, {state, 1, 0}}.

handle_call(bump, _From, S) ->
    N = element(3, S) + 1,
    {reply, N, setelement(3, S, N)};
handle_call(get, _From, S) -> {reply, element(3, S), S};
handle_call(vsn, _From, S) -> {reply, {code, v1, state, element(2, S)}, S}.

handle_cast(_Msg, S) -> {noreply, S}.
handle_info(_Msg, S) -> {noreply, S}.

%% The first version: nothing older to convert to. (A rollback *to* v1
%% runs the newer version's `code_change({down, _}, ...)`.)
code_change(_Vsn, S, _Extra) -> {ok, S}.
