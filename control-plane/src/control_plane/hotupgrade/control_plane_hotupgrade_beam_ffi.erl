%% FFI backing for control_plane/hotupgrade/beam_analysis.gleam and
%% control_plane/hotupgrade/relup.gleam. Deliberately thin - data
%% marshaling and direct calls into beam_lib/erl_prettypr/erl_syntax/
%% systools/file:consult, no classification policy here; that's the
%% Gleam side's job (module_diff.gleam).
-module(control_plane_hotupgrade_beam_ffi).
-export([
    read_app_file/1,
    module_md5/1,
    module_exports/1,
    module_behaviours/1,
    module_native/1,
    local_loops/1,
    function_sources/1,
    write_appup/5,
    write_rel_file/5,
    make_relup/4,
    erts_version/0,
    otp_app_version/1
]).

%% {ok, {Name, Vsn, Deps, Modules}} | {error, Reason} - the handful of
%% .app fields this task actually needs, as plain strings rather than
%% atoms, so the Gleam side never has to round-trip an
%% erlang-atom-shaped Dynamic.
read_app_file(Path) ->
    case file:consult(unicode:characters_to_list(Path)) of
        {ok, [{application, Name, Props}]} ->
            Vsn = proplists:get_value(vsn, Props, ""),
            Deps = proplists:get_value(applications, Props, []),
            Modules = proplists:get_value(modules, Props, []),
            {ok,
                {atom_to_binary(Name, utf8), unicode:characters_to_binary(Vsn),
                    [atom_to_binary(D, utf8) || D <- Deps],
                    [atom_to_binary(M, utf8) || M <- Modules]}};
        {ok, _other} ->
            {error, <<"unexpected .app file shape">>};
        {error, Reason} ->
            {error, unicode:characters_to_binary(io_lib:format("~p", [Reason]))}
    end.

%% {ok, Digest} | {error, Reason} - Digest as a BitArray the Gleam side
%% compares with plain `==`, rather than this module deciding what
%% "changed" means.
module_md5(BeamPath) ->
    case beam_lib:md5(unicode:characters_to_list(BeamPath)) of
        {ok, {_Mod, Digest}} -> {ok, Digest};
        {error, beam_lib, Reason} ->
            {error, unicode:characters_to_binary(io_lib:format("~p", [Reason]))}
    end.

%% {ok, [{Name, Arity}]} | {error, Reason} - `module_info/0,1` (present
%% on every compiled module, not something the source itself exports)
%% filtered out, since it's never a meaningful hot-upgrade signal and
%% would otherwise show up as a spurious "common export" on every
%% single module compared.
module_exports(BeamPath) ->
    case beam_lib:chunks(unicode:characters_to_list(BeamPath), [exports]) of
        {ok, {_Mod, [{exports, Exports}]}} ->
            Filtered = [
                {atom_to_binary(Name, utf8), Arity}
             || {Name, Arity} <- Exports, Name =/= module_info
            ],
            {ok, Filtered};
        {error, beam_lib, Reason} ->
            {error, unicode:characters_to_binary(io_lib:format("~p", [Reason]))}
    end.

%% {ok, [Behaviour]} | {error, Reason} - the `-behaviour(X)`/`-behavior(X)`
%% attribute values (there can be more than one), as strings. `[]` for
%% a module that declares none - not an error, most modules don't.
module_behaviours(BeamPath) ->
    case beam_lib:chunks(unicode:characters_to_list(BeamPath), [attributes]) of
        {ok, {_Mod, [{attributes, Attrs}]}} ->
            Behaviours = lists:flatten([
                V
             || {K, V} <- Attrs, K =:= behaviour orelse K =:= behavior
            ]),
            {ok, [atom_to_binary(B, utf8) || B <- Behaviours]};
        {error, beam_lib, Reason} ->
            {error, unicode:characters_to_binary(io_lib:format("~p", [Reason]))}
    end.

%% {ok, [{{Name, Arity}, SourceText}]} | {error, notfound | Reason} -
%% every top-level function form's abstract code, pretty-printed back
%% to canonical source text via erl_prettypr/erl_syntax. Pretty-
%% printing (rather than comparing the raw abstract terms directly) is
%% what makes the comparison position-independent for free: the
%% printed text has no line/column numbers left in it at all, so two
%% functions that only differ in *where* in the file they were written
%% correctly compare equal - `beam_lib`'s raw abstract_code chunk
%% embeds a `{Line, Col}` (or plain integer, depending on the node) in
%% almost every node, which would otherwise make two byte-identical
%% recompiles of unmoved code look "changed" for no real reason.
%% `no_abstract_code` (a plain compile without `debug_info`) is
%% `{error, notfound}` here - gleam's own compiler embeds full abstract
%% code by default (confirmed directly against a real compiled .beam,
%% not assumed), so this only matters for a hand-compiled test fixture
%% built without `+debug_info`.
function_sources(BeamPath) ->
    case beam_lib:chunks(unicode:characters_to_list(BeamPath), [abstract_code]) of
        {ok, {_Mod, [{abstract_code, {raw_abstract_v1, Forms}}]}} ->
            Sources = [
                {{atom_to_binary(Name, utf8), Arity},
                    unicode:characters_to_binary(
                        erl_prettypr:format(erl_syntax:form_list([F]))
                    )}
             || {function, _Anno, Name, Arity, _Clauses} = F <- Forms
            ],
            {ok, Sources};
        {ok, {_Mod, [{abstract_code, no_abstract_code}]}} ->
            {error, <<"notfound">>};
        {error, beam_lib, Reason} ->
            {error, unicode:characters_to_binary(io_lib:format("~p", [Reason]))}
    end.

%% Writes `Term` to `Path` in the `~p.~n` shape `file:consult/1` (and
%% `systools`, which reads `.rel`/`.app`/`.appup` files the same way)
%% expects: one term, one trailing dot, done. Both `write_appup/5` and
%% `write_rel_file/5` build their own Erlang term shape internally and
%% go through this one function to serialise it, rather than each
%% hand-formatting text - exactly one place has to get Erlang term
%% syntax right.
%% `{ok, nil}`/`{error, Reason}`, not the bare atoms `ok`/`error` -
%% this crosses into Gleam as a `Result(Nil, String)`, and Gleam's own
%% `Ok`/`Error` constructors always compile to 2-element tuples
%% (`{ok, Value}`/`{error, Reason}`), never a bare atom - returning
%% plain `ok` here produced a real `CaseClause(Ok)` crash on the Gleam
%% side the first time this was tried (a `case` expecting a 2-tuple
%% pattern, handed a bare atom instead), not a hypothetical concern.
write_terms_file(Path, Term) ->
    Text = io_lib:format("~p.~n", [Term]),
    case file:write_file(unicode:characters_to_list(Path), Text) of
        ok -> {ok, nil};
        {error, Reason} ->
            {error, unicode:characters_to_binary(io_lib:format("~p", [Reason]))}
    end.

%% Builds `{NewVsn, [{OldVsn, UpInstrs}], [{OldVsn, DownInstrs}]}` (the
%% standard `.appup` shape) from plain `{Kind, ModuleName}` pairs - the
%% Gleam side (`module_diff.gleam`'s classification, turned into
%% instructions by `appup.gleam`) decides *which* instructions and in
%% what order; converting a instruction-kind string into the actual
%% Erlang instruction tuple, and everything into valid Erlang term
%% syntax on disk, stays entirely on this side of the boundary.
write_appup(Path, NewVsn, OldVsn, UpInstrs, DownInstrs) ->
    Up = [to_instruction(Kind, Mod) || {Kind, Mod} <- UpInstrs],
    Down = [to_instruction(Kind, Mod) || {Kind, Mod} <- DownInstrs],
    Term =
        {unicode:characters_to_list(NewVsn),
            [{unicode:characters_to_list(OldVsn), Up}],
            [{unicode:characters_to_list(OldVsn), Down}]},
    write_terms_file(Path, Term).

to_instruction(<<"load_module">>, Mod) ->
    %% soft_purge before AND after: a hard purge kills any process still
    %% running the second-oldest version of the module - the classic cause of
    %% dropped connections. release_handler checks soft_purge pre-purges
    %% before it changes anything (release_handler_1:check_old_processes/2),
    %% so an upgrade that would kill a process is refused cleanly.
    {load_module, binary_to_atom(Mod, utf8), soft_purge, soft_purge, []};
to_instruction(<<"add_module">>, Mod) ->
    {add_module, binary_to_atom(Mod, utf8)};
to_instruction(<<"delete_module">>, Mod) ->
    {delete_module, binary_to_atom(Mod, utf8)};
to_instruction(<<"update_advanced">>, Mod) ->
    {update, binary_to_atom(Mod, utf8), {advanced, []}, soft_purge, soft_purge, []}.

%% Builds `{release, {Name, Vsn}, {erts, ErtsVsn}, [{App, AppVsn}, ...]}`
%% (the standard `.rel` shape `systools` reads) from plain strings -
%% `rel_file.gleam` decides which apps (and which kernel/stdlib/sasl
%% versions) belong in the list.
write_rel_file(Path, Name, Vsn, ErtsVsn, Apps) ->
    AppTuples = [
        {binary_to_atom(App, utf8), unicode:characters_to_list(AppVsn)}
     || {App, AppVsn} <- Apps
    ],
    Term =
        {release, {unicode:characters_to_list(Name), unicode:characters_to_list(Vsn)},
            {erts, unicode:characters_to_list(ErtsVsn)}, AppTuples},
    write_terms_file(Path, Term).

%% `{ok, nil}`/`{error, Reason}` (see `write_terms_file`'s own comment
%% on why not the bare atoms `systools:make_relup/4` itself actually
%% returns) - thin wrapper over `systools:make_relup/4`. `PathDirs`
%% must already contain every app+version referenced by either `.rel`
%% file (old and new alike) - kernel/stdlib/sasl are resolved
%% automatically from the running system's own code path and
%% deliberately not included by the Gleam side (confirmed directly:
%% `make_relup` succeeds with no explicit path entries for them at
%% all). Writes `relup` into `OutDir` on success.
make_relup(NewRelName, OldRelName, PathDirs, OutDir) ->
    Paths = [unicode:characters_to_list(P) || P <- PathDirs],
    Result = systools:make_relup(
        unicode:characters_to_list(NewRelName),
        [unicode:characters_to_list(OldRelName)],
        [unicode:characters_to_list(OldRelName)],
        [{path, Paths}, {outdir, unicode:characters_to_list(OutDir)}, silent]
    ),
    case Result of
        ok ->
            {ok, nil};
        {ok, _Relup, _Module, _Warnings} ->
            {ok, nil};
        {error, _Module, Reason} ->
            {error, unicode:characters_to_binary(io_lib:format("~p", [Reason]))};
        error ->
            {error, <<"systools:make_relup failed with no further detail">>}
    end.

erts_version() ->
    unicode:characters_to_binary(erlang:system_info(version)).

%% `{ok, Vsn}`/`{error, nil}` - a Gleam `Result(String, Nil)`'s `Error`
%% constructor compiles to the 2-tuple `{error, nil}`, not the bare
%% atom `error` (see `write_terms_file`'s own comment on the identical
%% mistake this module already made once with `Result(Nil, String)`'s
%% `Ok` side). Used to fill in kernel/stdlib/sasl's own version numbers
%% in a synthesized `.rel` file, read from whatever OTP installation is
%% actually running this code (the same one `systools` will resolve
%% those three applications against) - never hardcoded, so this
%% doesn't quietly drift from the real runtime's own versions.
otp_app_version(AppName) ->
    App = binary_to_atom(AppName, utf8),
    _ = application:load(App),
    case application:get_key(App, vsn) of
        {ok, Vsn} -> {ok, unicode:characters_to_binary(Vsn)};
        undefined -> {error, nil}
    end.

%% {ok, boolean()} - does this module contain native code that can't be
%% hot-upgraded safely (NIFs and port drivers hold C-level state and code
%% pointers a BEAM code swap knows nothing about)? True for an `-on_load`
%% attribute (how a NIF library gets loaded) or a call to
%% `erlang:load_nif/2` / `erl_ddll:load*` anywhere in the module. The
%% call check needs abstract code (gleam always embeds it); a module
%% compiled without it is judged on `-on_load` alone.
module_native(BeamPath) ->
    Path = unicode:characters_to_list(BeamPath),
    case beam_lib:chunks(Path, [attributes, abstract_code]) of
        {ok, {_Mod, Chunks}} ->
            Attrs = proplists:get_value(attributes, Chunks, []),
            OnLoadAttr = proplists:is_defined(on_load, Attrs),
            %% The compiler doesn't keep `-on_load` in the `attributes`
            %% chunk, only in the abstract code.
            InCode = case proplists:get_value(abstract_code, Chunks) of
                {raw_abstract_v1, Forms} ->
                    contains(Forms, fun native_call/1) orelse
                        contains(Forms, fun on_load_attr/1);
                _ -> false
            end,
            {ok, OnLoadAttr orelse InCode};
        {error, beam_lib, Reason} ->
            {error, unicode:characters_to_binary(io_lib:format("~p", [Reason]))}
    end.

native_call({call, _, {remote, _, {atom, _, erlang}, {atom, _, load_nif}}, _}) -> true;
native_call({call, _, {remote, _, {atom, _, erl_ddll}, {atom, _, F}}, _})
  when F =:= load; F =:= load_driver; F =:= try_load -> true;
native_call(_) -> false.

on_load_attr({attribute, _, on_load, _}) -> true;
on_load_attr(_) -> false.

%% {ok, [<<"name/arity">>]} - functions that loop by calling themselves
%% *locally* (`loop(State) -> receive ... -> loop(New) end`) rather than
%% through their module (`?MODULE:loop(New)`). A local call never
%% switches to newly loaded code, so such a process keeps running the
%% old version until it exits - and is what a *second* upgrade's purge
%% then kills (the "old-old code" hazard). Heuristic: a function with a
%% `receive` in its body and a local call to itself (same name and
%% arity). OTP behaviours don't loop this way in user code, so this only
%% fires on hand-written process loops.
local_loops(BeamPath) ->
    case beam_lib:chunks(unicode:characters_to_list(BeamPath), [abstract_code]) of
        {ok, {_Mod, [{abstract_code, {raw_abstract_v1, Forms}}]}} ->
            Loops = [
                <<(atom_to_binary(Name, utf8))/binary, "/", (integer_to_binary(Arity))/binary>>
             || {function, _Anno, Name, Arity, Clauses} <- Forms,
                contains(Clauses, fun is_receive/1),
                contains(Clauses, fun(T) -> is_local_call(T, Name, Arity) end)
            ],
            {ok, Loops};
        {ok, {_Mod, [{abstract_code, no_abstract_code}]}} ->
            {ok, []};
        {error, beam_lib, Reason} ->
            {error, unicode:characters_to_binary(io_lib:format("~p", [Reason]))}
    end.

is_receive({'receive', _, _}) -> true;
is_receive({'receive', _, _, _, _}) -> true;
is_receive(_) -> false.

is_local_call({call, _, {atom, _, Name}, Args}, Name, Arity) -> length(Args) =:= Arity;
is_local_call(_, _, _) -> false.

%% Does any node in the (abstract-code) term satisfy `Pred`? A plain
%% structural walk - abstract forms are nested tuples and lists.
contains(Term, Pred) ->
    Pred(Term) orelse
        case Term of
            T when is_tuple(T) -> lists:any(fun(E) -> contains(E, Pred) end, tuple_to_list(T));
            [H | T] -> contains(H, Pred) orelse contains(T, Pred);
            _ -> false
        end.
