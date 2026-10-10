-module(rbapp_sup).
-behaviour(supervisor).
-export([start_link/0, init/1]).

start_link() -> supervisor:start_link({local, ?MODULE}, ?MODULE, []).

init([]) ->
    {ok, {#{strategy => one_for_one, intensity => 3, period => 5},
          [#{id => rbapp_counter,
             start => {rbapp_counter, start_link, []},
             restart => permanent,
             modules => [rbapp_counter]}]}}.
