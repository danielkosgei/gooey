%% The data-collection half of the guest observe agent: one function,
%% `sample/2`, that reads a running BEAM node's own health numbers and
%% returns them as a map ready for `json:encode/1`. Runs *inside* the
%% tenant release's node, next to `gooey_upgrade_agent` (see
%% `gooey_observe_agent` for the timer, the bounded buffer, the sequence
%% numbers and the TCP side, and docs/node-observability.md for the
%% design).
%%
%% Plain OTP stdlib/kernel only, like the rest of the guest agent: the
%% tenant's node has no hex dependencies we could count on, so this does
%% not use `recon` or `observer_cli`. What those two (and the `observer`
%% GUI) read is `erlang:processes/0`, `process_info/2`, `erlang:memory/0`
%% and `supervisor:which_children/1`; this reads the same, and the
%% verification in docs/node-observability.md compares it with them.
%%
%% **Never collected**, deliberately: message contents
%% (`process_info(Pid, messages)`), process dictionaries, process or
%% supervisor state (`sys:get_state`). They copy data across heaps and
%% can contain secrets. What is collected is names, initial calls,
%% counters and sizes - and supervisor child *ids*, which are program
%% text chosen by the app author (printed with a depth and length cap).
%%
%% **Units**: `memory` is bytes (`process_info(memory)` and
%% `erlang:memory/0` already are). `heap_size`/`stack_size` are in
%% *words* and are not reported, so nothing here needs converting.
%%
%% **Cost**: one pass over `erlang:processes()` with one
%% `process_info/2` call per process - O(processes), exactly what
%% `recon:proc_count/2` does - plus one `supervisor:which_children/1`
%% per supervisor. It does not suspend or lock any process. The caller
%% (`gooey_observe_agent`) runs it in a process of its own at low
%% priority so a slow scan never delays its timer.
-module(gooey_observe).

-export([sample/2, new_state/0, normalize_opts/1, default_opts/0,
         tree/1, tree_of/3, scan/2, scan_top/3, top/2, guarded/2, fmt/1]).

-define(SCHEMA, 1).

%% The state carried from one sample to the next: just enough to turn
%% cumulative reduction counters into rates.
-record(prev, {at_ms = undefined,
               total_reductions = undefined,
               by_pid = #{}}).

default_opts() ->
    #{top_n => 10,
      call_timeout_ms => 500,
      max_tree_nodes => 500,
      max_children_per_supervisor => 100,
      max_tree_depth => 12,
      max_snapshot_bytes => 262144,
      max_duty_percent => 5,
      interval_ms => 5000}.

%% Clamps every option into a range that keeps a sample cheap. Unknown
%% keys are dropped, missing ones defaulted.
normalize_opts(Given) ->
    Defaults = default_opts(),
    Merged = maps:merge(Defaults, maps:with(maps:keys(Defaults), Given)),
    Ranges = #{top_n => {1, 50},
               call_timeout_ms => {10, 5000},
               max_tree_nodes => {0, 5000},
               max_children_per_supervisor => {1, 1000},
               max_tree_depth => {1, 30},
               max_snapshot_bytes => {4096, 4194304},
               max_duty_percent => {1, 50},
               interval_ms => {0, 3600000}},
    maps:map(fun(K, V) ->
                 {Lo, Hi} = maps:get(K, Ranges),
                 case is_integer(V) of
                     true -> max(Lo, min(Hi, V));
                     false -> maps:get(K, Defaults)
                 end
             end, Merged).

new_state() -> #prev{}.

%% One snapshot. `Opts` has been through `normalize_opts/1`. Returns
%% `{Snapshot, NewState}`; the snapshot has no `seq` yet - the agent
%% numbers it when it stores it.
sample(Opts, Prev = #prev{}) ->
    T0 = erlang:monotonic_time(microsecond),
    R0 = own_reductions(),
    NowMs = erlang:system_time(millisecond),
    TopN = maps:get(top_n, Opts),
    {Count, Top, ByPid} = scan_top(Prev#prev.by_pid,
                                   Prev#prev.at_ms =/= undefined, TopN),
    {TotalRed, _} = erlang:statistics(reductions),
    IntervalMs = case Prev#prev.at_ms of
                     undefined -> null;
                     At -> NowMs - At
                 end,
    TotalDelta = case Prev#prev.total_reductions of
                     undefined -> null;
                     PT when TotalRed >= PT -> TotalRed - PT;
                     _ -> null
                 end,
    Tree = tree(Opts),
    T1 = erlang:monotonic_time(microsecond),
    Snapshot = #{
        schema => ?SCHEMA,
        taken_at_ms => NowMs,
        node => fmt(node()),
        otp_release => list_to_binary(erlang:system_info(otp_release)),
        uptime_ms => element(1, erlang:statistics(wall_clock)),
        memory => maps:from_list(erlang:memory()),
        system => system(),
        reductions => #{total => TotalRed,
                        delta => TotalDelta,
                        interval_ms => IntervalMs},
        process_count => Count,
        top => #{n => TopN,
                 memory => procs(maps:get(memory, Top)),
                 reductions => procs(maps:get(reductions, Top)),
                 reductions_rate => case IntervalMs of
                                        null -> [];
                                        _ -> procs(maps:get(delta, Top))
                                    end,
                 message_queue_len => procs(maps:get(message_queue_len, Top))},
        tree => Tree,
        cost => #{scan_us => T1 - T0,
                  reductions => own_reductions() - R0}
    },
    NewPrev = #prev{at_ms = NowMs, total_reductions = TotalRed, by_pid = ByPid},
    {Snapshot, NewPrev}.

own_reductions() ->
    {reductions, R} = process_info(self(), reductions),
    R.

system() ->
    #{process_limit => erlang:system_info(process_limit),
      port_count => erlang:system_info(port_count),
      port_limit => erlang:system_info(port_limit),
      atom_count => erlang:system_info(atom_count),
      atom_limit => erlang:system_info(atom_limit),
      ets_count => erlang:system_info(ets_count),
      schedulers_online => erlang:system_info(schedulers_online),
      run_queue => erlang:statistics(run_queue),
      wordsize => erlang:system_info(wordsize)}.

%% ---------------------------------------------------------------- scan

%% What one process contributes: {Pid, Memory, Reductions, MailboxLen,
%% ReductionsSinceLastSample}, or `gone`. `Prev` maps pid -> reductions at the
%% last sample. A pid whose counter went *down* is a different process that
%% reused the identifier: its delta is its whole counter.
read(Pid, Prev, HavePrev) ->
    case process_info(Pid, [memory, reductions, message_queue_len]) of
        [{memory, M}, {reductions, R}, {message_queue_len, Q}] ->
            D = case {HavePrev, maps:find(Pid, Prev)} of
                    {false, _} -> 0;
                    {true, {ok, P}} when R >= P -> R - P;
                    {true, _} -> R
                end,
            {Pid, M, R, Q, D};
        _ ->
            %% Exited between processes/0 and process_info/2.
            gone
    end.

%% Every live process as an entry (see `read/3`), and the map of reductions
%% for the next sample, which only ever holds pids alive at *this* scan (a map
%% that only grows would leak). The sampler itself uses `scan_top/3`, which
%% never builds this list; this is the plain form, for tests and for anyone
%% who wants all of it.
scan(Prev, HavePrev) ->
    lists:foldl(
      fun(Pid, {Acc, Next}) ->
              case read(Pid, Prev, HavePrev) of
                  {_, _, R, _, _} = Entry -> {[Entry | Acc], Next#{Pid => R}};
                  gone -> {Acc, Next}
              end
      end, {[], #{}}, erlang:processes()).

%% The same scan, folded straight into the top-N lists: the number of
%% processes, the top N by each measure, and the map for the next sample. A
%% node with a hundred thousand processes never has a hundred-thousand-entry
%% list of them in memory.
%%
%% Each measure's list is kept ascending with its smallest key alongside, at
%% most N long, so a process that does not beat the smallest - nearly all of
%% them, once N are held - costs one comparison.
scan_top(Prev, HavePrev, N) ->
    Empty = {0, 0, []},
    {Count, {M, R, D, Q}, Next} =
        lists:foldl(
          fun(Pid, {C, Tops = {AM, AR, AD, AQ}, Next}) ->
                  case read(Pid, Prev, HavePrev) of
                      {_, Mem, Red, Queue, Delta} = E ->
                          {C + 1,
                           {keep(Mem, E, AM, N), keep(Red, E, AR, N),
                            keep(Delta, E, AD, N), keep(Queue, E, AQ, N)},
                           Next#{Pid => Red}};
                      gone ->
                          {C, Tops, Next}
                  end
          end, {0, {Empty, Empty, Empty, Empty}, #{}}, erlang:processes()),
    {Count,
     #{memory => ranked(M), reductions => ranked(R), delta => ranked(D),
       message_queue_len => ranked(Q)},
     Next}.

%% Top-N of a list of entries, by the same rule (for tests: the reference
%% is a full sort of `scan/2`'s list).
top(Entries, N) when is_list(Entries) ->
    Empty = {0, 0, []},
    {M, R, D, Q} = lists:foldl(
                     fun(E = {_, Mem, Red, Queue, Delta}, {AM, AR, AD, AQ}) ->
                             {keep(Mem, E, AM, N), keep(Red, E, AR, N),
                              keep(Delta, E, AD, N), keep(Queue, E, AQ, N)}
                     end, {Empty, Empty, Empty, Empty}, Entries),
    #{memory => ranked(M), reductions => ranked(R), delta => ranked(D),
      message_queue_len => ranked(Q)}.

%% {Count, Smallest, [{{Key, Pid}, Entry}] ascending}. Ranked by key, and for
%% equal keys by pid, larger first - the order `recon:proc_count/2` gives, so
%% the two agree even when processes tie (heaps are sized in fixed steps, so
%% ties in memory are common).
keep(Key, E, {Count, _Min, L}, N) when Count < N ->
    NewL = insert({Key, element(1, E)}, E, L),
    {Count + 1, element(1, hd(NewL)), NewL};
keep(Key, E, {Count, Min, L}, _N) when {Key, element(1, E)} > Min ->
    [_Smallest | Rest] = L,
    NewL = insert({Key, element(1, E)}, E, Rest),
    {Count, element(1, hd(NewL)), NewL};
keep(_Key, _E, Held, _N) ->
    Held.

insert(Rank, E, [{K, _} = H | T]) when K < Rank -> [H | insert(Rank, E, T)];
insert(Rank, E, L) -> [{Rank, E} | L].

%% Largest first.
ranked({_, _, L}) -> [E || {_, E} <- lists:reverse(L)].

procs(Entries) ->
    [proc(E) || E <- Entries].

%% A process's identity: name, initial call, where it is now. Looked up
%% for the few processes that made a top list, not for every process.
proc({Pid, M, R, Q, D}) ->
    Info = case process_info(Pid, [registered_name, current_function, status]) of
               undefined -> [];
               L -> L
           end,
    #{pid => fmt(Pid),
      name => case lists:keyfind(registered_name, 1, Info) of
                  {registered_name, Name} -> fmt(Name);
                  _ -> null
              end,
      initial_call => initial_call(Pid),
      current_function => case lists:keyfind(current_function, 1, Info) of
                              {current_function, MFA} -> fmt(MFA);
                              _ -> null
                          end,
      status => case lists:keyfind(status, 1, Info) of
                    {status, S} -> fmt(S);
                    _ -> null
                end,
      memory => M,
      reductions => R,
      reductions_delta => D,
      message_queue_len => Q}.

initial_call(Pid) ->
    try proc_lib:translate_initial_call(Pid) of
        {Mod, Fun, Arity} -> fmt({Mod, Fun, Arity});
        _ -> null
    catch _:_ -> null
    end.

%% ---------------------------------------------------------------- tree

%% The supervision tree: every running application's top process, and
%% under each supervisor its children. Bounded by `max_tree_nodes` in
%% total, `max_children_per_supervisor` per supervisor and
%% `max_tree_depth`; whatever is cut off is said so (`truncated`).
tree(Opts) ->
    put(gooey_observe_budget, maps:get(max_tree_nodes, Opts)),
    put(gooey_observe_truncated, false),
    try
        Apps = [app_node(A, Opts)
                || A <- lists:sort(safe_which_applications())],
        #{apps => Apps,
          truncated => get(gooey_observe_truncated)}
    after
        erase(gooey_observe_budget),
        erase(gooey_observe_truncated)
    end.

%% The subtree under one supervisor process, for callers (and tests)
%% that want a part of the tree rather than every application.
tree_of(Pid, Id, Opts) ->
    put(gooey_observe_budget, maps:get(max_tree_nodes, Opts)),
    put(gooey_observe_truncated, false),
    try
        #{root => node_of(Id, Pid, supervisor, Opts, 1, #{Pid => true}),
          truncated => get(gooey_observe_truncated)}
    after
        erase(gooey_observe_budget),
        erase(gooey_observe_truncated)
    end.

safe_which_applications() ->
    case guarded(fun() -> application:which_applications() end, 1000) of
        {ok, L} when is_list(L) -> L;
        _ -> []
    end.

app_node({App, _Desc, Vsn}, Opts) ->
    Top = case guarded(fun() -> top_supervisor(App) end,
                       maps:get(call_timeout_ms, Opts)) of
              {ok, {Pid, Name}} when is_pid(Pid) -> {Pid, Name};
              _ -> undefined
          end,
    #{app => fmt(App),
      vsn => fmt(Vsn),
      root => case Top of
                  undefined -> null;
                  {Pid1, Name1} ->
                      node_of(Name1, Pid1, undefined, Opts, 1, #{Pid1 => true})
              end}.

%% The process an application's master started, and the name it was
%% started under.
top_supervisor(App) ->
    case application_controller:get_master(App) of
        Master when is_pid(Master) ->
            case application_master:get_child(Master) of
                {Pid, Name} when is_pid(Pid) -> {Pid, Name};
                _ -> undefined
            end;
        _ -> undefined
    end.

%% One node of the tree. `Child` is what the parent reported: a pid,
%% `restarting`, or `undefined`. `Type` is the parent's word for what it
%% is (`supervisor`/`worker`), or `undefined` for an application's top
%% process, where the process's own initial call decides.
node_of(Id, Child, Type, Opts, Depth, Seen) ->
    take_budget(),
    Base = #{id => fmt(Id)},
    case Child of
        restarting ->
            Base#{state => <<"restarting">>, pid => null,
                  type => type_name(Type)};
        undefined ->
            Base#{state => <<"undefined">>, pid => null,
                  type => type_name(Type)};
        Pid when is_pid(Pid) ->
            live_node(Base, Pid, Type, Opts, Depth, Seen);
        Other ->
            Base#{state => <<"unknown">>, pid => fmt(Other),
                  type => type_name(Type)}
    end.

live_node(Base, Pid, Type, Opts, Depth, Seen) ->
    case process_info(Pid, [memory, message_queue_len, reductions]) of
        undefined ->
            Base#{state => <<"dead">>, pid => fmt(Pid),
                  type => type_name(Type)};
        Info ->
            IsSup = Type =:= supervisor orelse
                    (Type =:= undefined andalso is_supervisor_proc(Pid)),
            Node = Base#{state => <<"running">>,
                         pid => fmt(Pid),
                         type => case IsSup of
                                     true -> <<"supervisor">>;
                                     false -> type_name(Type)
                                 end,
                         initial_call => initial_call(Pid),
                         memory => proplists:get_value(memory, Info),
                         message_queue_len =>
                             proplists:get_value(message_queue_len, Info),
                         reductions => proplists:get_value(reductions, Info)},
            case IsSup of
                true -> add_children(Node, Pid, Opts, Depth, Seen);
                false -> Node
            end
    end.

type_name(supervisor) -> <<"supervisor">>;
type_name(worker) -> <<"worker">>;
type_name(_) -> <<"unknown">>.

%% Only a process that *is* a supervisor may be sent `which_children`: a
%% plain gen_server would crash on it.
is_supervisor_proc(Pid) ->
    try proc_lib:translate_initial_call(Pid) of
        {supervisor, _, _} -> true;
        _ -> false
    catch _:_ -> false
    end.

add_children(Node, Pid, Opts, Depth, Seen) ->
    case Depth >= maps:get(max_tree_depth, Opts) of
        true ->
            mark_truncated(),
            Node#{children => [], children_truncated => true};
        false ->
            Timeout = maps:get(call_timeout_ms, Opts),
            case guarded(fun() -> supervisor:which_children(Pid) end, Timeout) of
                {ok, Children} when is_list(Children) ->
                    Max = maps:get(max_children_per_supervisor, Opts),
                    Total = length(Children),
                    Kept = lists:sublist(Children, Max),
                    Nodes = lists:filtermap(
                              fun(C) -> child_node(C, Opts, Depth, Seen) end,
                              Kept),
                    Cut = Total > Max,
                    case Cut of true -> mark_truncated(); false -> ok end,
                    Node#{children => Nodes, child_count => Total,
                          children_truncated => Cut};
                {ok, _} ->
                    Node#{children => [], error => <<"unexpected reply">>};
                {error, timeout} ->
                    Node#{children => [], error => <<"timeout">>};
                {error, Reason} ->
                    Node#{children => [], error => fmt(Reason)}
            end
    end.

child_node({Id, Child, Type, Modules}, Opts, Depth, Seen) ->
    case budget_left() of
        false ->
            mark_truncated(),
            false;
        true ->
            case is_pid(Child) andalso maps:is_key(Child, Seen) of
                true -> false;     % a supervisor reachable twice: once is enough
                false ->
                    Seen1 = case is_pid(Child) of
                                true -> Seen#{Child => true};
                                false -> Seen
                            end,
                    Node = node_of(Id, Child, Type, Opts, Depth + 1, Seen1),
                    {true, Node#{modules => fmt(Modules)}}
            end
    end;
child_node(_Other, _Opts, _Depth, _Seen) ->
    false.

budget_left() -> get(gooey_observe_budget) > 0.
take_budget() -> put(gooey_observe_budget, get(gooey_observe_budget) - 1).
mark_truncated() -> put(gooey_observe_truncated, true).

%% ------------------------------------------------------------- helpers

%% Runs `Fun` in a process of its own and waits at most `Timeout` ms:
%% `{ok, Result}`, `{error, timeout}`, or `{error, Reason}` if it
%% crashed. A call into a busy, restarting or wedged process can block
%% (or exit) for a long time; this makes such a call cost at most
%% `Timeout` and never take the caller with it.
guarded(Fun, Timeout) ->
    Self = self(),
    Ref = make_ref(),
    {Pid, Mon} = spawn_opt(fun() ->
                                   Result = try {ok, Fun()}
                                            catch _:R -> {error, R}
                                            end,
                                   Self ! {Ref, Result}
                           end, [monitor]),
    receive
        {Ref, Result} ->
            erlang:demonitor(Mon, [flush]),
            Result;
        {'DOWN', Mon, process, Pid, Reason} ->
            %% It died without answering (killed).
            receive {Ref, Result} -> Result after 0 -> {error, Reason} end
    after Timeout ->
            exit(Pid, kill),
            erlang:demonitor(Mon, [flush]),
            receive {Ref, _} -> ok after 0 -> ok end,
            {error, timeout}
    end.

%% Any term as a short binary: `~0P` with a depth bound, cut at 160
%% characters. Pids, names, mfa tuples and supervisor ids all go through
%% here so nothing in a snapshot is a non-JSON term.
fmt(Term) ->
    Bin = case is_list(Term) andalso io_lib:printable_unicode_list(Term) of
              true -> unicode:characters_to_binary(Term);
              false -> unicode:characters_to_binary(io_lib:format("~0P", [Term, 10]))
          end,
    case byte_size(Bin) > 160 of
        true -> <<(binary:part(Bin, 0, 157))/binary, "...">>;
        false -> Bin
    end.
