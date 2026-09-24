%% v2, broken: the upgrade itself fails - `code_change/3` crashes, so the
%% counter's state can't be migrated. release_handler aborts the install
%% (or the agent's own migration fails) and the node must stay on v1.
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

code_change({down, _}, {state, 2, Count, _Label}, _Extra) -> {ok, {state, 1, Count}};
code_change(_Vsn, _S, _Extra) -> erlang:error(fault_injected_in_code_change).
