%% v2_crash_loop's new subtree: a worker that crashes 100ms after every
%% start, under a supervisor that gives up after 3 restarts in 5s.
-module(rbapp_flaky_sup).
-behaviour(supervisor).
-export([start_link/0, init/1, start_worker/0]).

start_link() -> supervisor:start_link({local, ?MODULE}, ?MODULE, []).

init([]) ->
    {ok, {#{strategy => one_for_one, intensity => 3, period => 5},
          [#{id => flaky_worker,
             start => {?MODULE, start_worker, []},
             restart => permanent}]}}.

start_worker() ->
    Pid = spawn_link(fun() ->
        timer:sleep(100),
        erlang:error(fault_injected_crash_loop)
    end),
    {ok, Pid}.
