%% The application the end-to-end test watches, and its supervisors:
%%
%%   e2e_demo_sup            one_for_one
%%     worker_a, worker_b    workers (e2e_worker)
%%     pool_sup              one_for_one
%%       conn_1, conn_2      workers
%%     parked                a worker the test stops and starts again
%%
%% Every process is registered as e2e_<id>, so the test can kill it by name.
-module(e2e_demo).
-behaviour(application).
-behaviour(supervisor).

-export([start/2, stop/1, init/1]).

start(_Type, _Args) ->
    supervisor:start_link({local, e2e_demo_sup}, ?MODULE, top).

stop(_State) ->
    ok.

init(top) ->
    {ok, {#{strategy => one_for_one, intensity => 100, period => 1},
          [worker(worker_a), worker(worker_b),
           #{id => pool_sup,
             start => {supervisor, start_link, [{local, e2e_pool_sup}, ?MODULE, pool]},
             type => supervisor},
           worker(parked)]}};
init(pool) ->
    {ok, {#{strategy => one_for_one, intensity => 100, period => 1},
          [worker(conn_1), worker(conn_2)]}}.

worker(Id) ->
    Name = list_to_atom("e2e_" ++ atom_to_list(Id)),
    #{id => Id, start => {e2e_worker, start_link, [Name]}, type => worker}.
