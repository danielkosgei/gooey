%% Supervises every connection process (`temporary` - a crashed
%% connection is a dropped client, not something to silently
%% resurrect with lost state) so a crashing connection handler shows up
%% in the logs as a supervisor `child_terminated` report, exactly what
%% the upgrade health gate watches for.
-module(ws_sup).
-behaviour(supervisor).
-export([start_link/0, start_conn/1, init/1]).

start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

start_conn(Sock) ->
    supervisor:start_child(?MODULE, [Sock]).

init([]) ->
    Child = #{id => ws_conn, start => {ws_conn, start_link, []}, restart => temporary},
    {ok, {#{strategy => simple_one_for_one, intensity => 10, period => 10}, [Child]}}.
