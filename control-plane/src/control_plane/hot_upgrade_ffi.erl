%% FFI backing `hot_upgrade.gleam`'s own packaging step - just the one
%% piece `hotupgrade.gleam`'s own FFI (`control_plane_hotupgrade_beam_ffi.erl`)
%% doesn't already cover: generating a `.boot`/`.script` boot script for
%% the new release, which `release_handler:install_release/2` requires
%% at `<releases_dir>/<new_vsn>/start.boot` (confirmed directly against
%% a real node - see `gooey_upgrade_agent.erl`'s own doc comment) but
%% `hotupgrade.gleam`'s own `relup.gleam` never had a reason to produce,
%% since the diffing task's own job stopped at `.appup`/`relup`
%% generation.
-module(hot_upgrade_ffi).
-export([make_script/2]).

%% `RelName` is a full path without its `.rel` extension (e.g.
%% `".../start"` for a `.rel` at `".../start.rel"`) - `systools:make_script/2`
%% reads that `.rel` and writes `RelName.script`/`RelName.boot`
%% alongside it, exactly the same "pass full paths, not bare names"
%% convention `control_plane_hotupgrade_beam_ffi.erl`'s own
%% `make_relup/4` already established for `new_rel_name`/`old_rel_name`.
make_script(RelName, PathDirs) ->
    Paths = [unicode:characters_to_list(P) || P <- PathDirs],
    Result = systools:make_script(
        unicode:characters_to_list(RelName),
        [{path, Paths}, silent, no_module_tests]
    ),
    case Result of
        ok -> {ok, nil};
        {ok, _Module, _Warnings} -> {ok, nil};
        {error, _Module, Reason} ->
            {error, unicode:characters_to_binary(io_lib:format("~p", [Reason]))};
        error ->
            {error, <<"systools:make_script failed with no further detail">>}
    end.
