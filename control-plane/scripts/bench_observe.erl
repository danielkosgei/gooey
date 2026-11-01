%% What one sample costs the node, by process count: the numbers in
%% docs/node-observability.md ("Overhead"). Run through
%% scripts/bench-observe.sh (the node needs a raised process limit).
%%
%% For each node size it fills the node with idle processes, takes several
%% samples with `gooey_observe:sample/2` exactly as the agent's sampler
%% process does, and reports: wall time of the scan, reductions the sampler
%% spent, the encoded size, and how late a 1 ms ticker ran while the scan was
%% going (the worst delay the rest of the node saw), against the same ticker
%% on an idle node.
-module(bench_observe).

-export([main/0]).

-define(SIZES, [1000, 10000, 100000, 400000]).
-define(SAMPLES, 7).

main() ->
    Opts = gooey_observe:normalize_opts(#{}),
    io:format("OTP ~s, ~B schedulers online~n~n",
              [erlang:system_info(otp_release), erlang:system_info(schedulers_online)]),
    io:format("~10s ~12s ~12s ~14s ~10s ~12s ~16s ~16s~n",
              ["processes", "scan p50 ms", "scan max ms", "reductions", "bytes",
               "sampler MB", "ticker late ms", "5 s interval"]),
    lists:foreach(fun(N) -> size(N, Opts) end, sizes()),
    halt(0).

%% BENCH_SIZES=1000,10000 to run fewer or other sizes.
sizes() ->
    case os:getenv("BENCH_SIZES") of
        false -> ?SIZES;
        L -> [list_to_integer(T) || T <- string:tokens(L, ",")]
    end.

size(N, Opts) ->
    Idle = [spawn(fun() -> receive stop -> ok end end)
            || _ <- lists:seq(1, N - erlang:system_info(process_count))],
    erlang:garbage_collect(),
    timer:sleep(200),
    Baseline = ticker_delay(fun() -> timer:sleep(300) end),
    %% The sampler as the agent runs it: its own process, low priority.
    Self = self(),
    Sampler = spawn_opt(fun() -> sampler(Self, Opts, gooey_observe:new_state()) end,
                        [{priority, low}]),
    Results = [begin
                   Late = ticker_delay(
                            fun() ->
                                    Sampler ! sample,
                                    receive
                                        {sampled, S} -> put(last_sample, S)
                                    after 120000 -> erlang:error(sampler_did_not_answer)
                                    end
                            end),
                   {erase(last_sample), Late}
               end || _ <- lists:seq(1, ?SAMPLES)],
    {memory, SamplerBytes} = process_info(Sampler, memory),
    Sampler ! stop,
    Costs = [maps:get(<<"scan_us">>, maps:get(<<"cost">>, S)) || {S, _} <- Results],
    Reds = [maps:get(<<"reductions">>, maps:get(<<"cost">>, S)) || {S, _} <- Results],
    Sizes = [byte_size(iolist_to_binary(json:encode(S))) || {S, _} <- Results],
    Lates = [L || {_, L} <- Results],
    P50 = median(Costs),
    io:format("~10B ~12.1f ~12.1f ~14B ~10B ~12.1f ~16s ~16s~n",
              [erlang:system_info(process_count), P50 / 1000, lists:max(Costs) / 1000,
               median(Reds), median(Sizes), SamplerBytes / 1048576,
               io_lib:format("~B (idle ~B)", [lists:max(Lates), Baseline]),
               io_lib:format("~.2f% of a core", [100 * P50 / 5000000])]),
    [P ! stop || P <- Idle],
    timer:sleep(500),
    ok.

sampler(Parent, Opts, State) ->
    receive
        sample ->
            %% The limit the agent gives its sampler (gooey_observe_agent).
            process_flag(max_heap_size,
                         #{size => 1000000 + 100 * erlang:system_info(process_count),
                           kill => true, error_logger => true}),
            {Snap, State1} = gooey_observe:sample(Opts, State),
            %% As JSON and back, so the keys are the ones a reader sees.
            Parent ! {sampled, json:decode(iolist_to_binary(json:encode(Snap)))},
            sampler(Parent, Opts, State1);
        stop -> ok
    end.

%% Runs `Work` while a process asks for a 1 ms sleep over and over, and
%% returns the worst time past 1 ms any one of those sleeps took.
ticker_delay(Work) ->
    Self = self(),
    Ticker = spawn_opt(fun() -> ticker(Self, 0) end, [{priority, high}]),
    Work(),
    Ticker ! stop,
    receive {ticker_max, Max} -> Max after 5000 -> -1 end.

ticker(Parent, Max) ->
    T0 = erlang:monotonic_time(microsecond),
    receive
        stop -> Parent ! {ticker_max, Max div 1000}
    after 1 ->
            Late = erlang:monotonic_time(microsecond) - T0 - 1000,
            ticker(Parent, max(Max, Late))
    end.

median(L) ->
    S = lists:sort(L),
    lists:nth((length(S) + 1) div 2, S).
