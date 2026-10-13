%% The edge's plain TCP listeners, each an accept loop spawning a process
%% per connection (HTTPS is ranch/cowboy's - `edge_proxy_https`):
%%
%%   http     :80, ACME challenges and redirects to HTTPS (`edge_proxy_conn:http`)
%%   metrics  loopback only, the Prometheus text (`edge_proxy_conn:metrics`)
%%
%% Connection processes aren't linked to the accept loop: restarting a
%% listener doesn't drop the connections in flight.
-module(edge_proxy_listener).

-export([start_link/2, port/1]).
-export([init/3]).

-define(HANDOVER_TIMEOUT_MS, 5000).

start_link(Kind, Port) ->
    proc_lib:start_link(?MODULE, init, [self(), Kind, Port]).

%% The port actually bound (tests listen on port 0).
port(Kind) ->
    [{_, Port}] = ets:lookup(edge_proxy_meta, {port, Kind}),
    Port.

init(Parent, Kind, Port) ->
    Opts = [binary, {active, false}, {reuseaddr, true}, {backlog, 1024}, {nodelay, true}
            | case Kind of metrics -> [{ip, {127, 0, 0, 1}}]; http -> [] end],
    case gen_tcp:listen(Port, Opts) of
        {ok, L} ->
            {ok, {_, Bound}} = inet:sockname(L),
            ets:insert(edge_proxy_meta, {{port, Kind}, Bound}),
            proc_lib:init_ack(Parent, {ok, self()}),
            accept(Kind, L);
        {error, Reason} ->
            proc_lib:init_fail(Parent, {error, {listen, Kind, Port, Reason}}, {exit, normal})
    end.

accept(Kind, L) ->
    case gen_tcp:accept(L) of
        {ok, Socket} ->
            Pid = spawn(fun() ->
                receive go -> serve(Kind, Socket)
                after ?HANDOVER_TIMEOUT_MS -> gen_tcp:close(Socket)
                end
            end),
            case gen_tcp:controlling_process(Socket, Pid) of
                ok -> Pid ! go;
                {error, _} -> exit(Pid, kill), gen_tcp:close(Socket)
            end,
            accept(Kind, L);
        {error, closed} -> exit(closed);
        {error, _} -> accept(Kind, L)
    end.

serve(http, Socket) -> edge_proxy_conn:http(Socket);
serve(metrics, Socket) -> edge_proxy_conn:metrics(Socket).
