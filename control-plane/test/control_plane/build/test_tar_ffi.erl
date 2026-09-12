%% Test-only helper: builds a real tar archive (via erl_tar's own create/3,
%% not hand-rolled bytes) so ingest_test.gleam's end-to-end tests exercise
%% genuine tar data through the same control_plane_build_tar_ffi.erl the
%% production code uses. erl_tar only ever writes to a real file, so this
%% writes to a uniquely-named temp file under the current working
%% directory (portable across the Windows/Linux dev split this repo has
%% hit before - no reliance on /tmp or $TMPDIR existing), reads it back,
%% and deletes it.
-module(test_tar_ffi).
-export([create/1]).

%% Entries :: [{Name :: binary(), Content :: binary()}]
%% Returns {ok, binary()} | {error, binary()}
create(Entries) ->
    {ok, Cwd} = file:get_cwd(),
    Unique = erlang:unique_integer([positive]),
    Path = filename:join(Cwd, "gooey-test-tar-" ++ integer_to_list(Unique) ++ ".tar"),
    ErlEntries = [{unicode:characters_to_list(Name), Content} || {Name, Content} <- Entries],
    Result = case erl_tar:create(Path, ErlEntries, []) of
        ok ->
            case file:read_file(Path) of
                {ok, Bin} -> {ok, Bin};
                {error, Reason} -> {error, format_reason(Reason)}
            end;
        {error, Reason} ->
            {error, format_reason(Reason)}
    end,
    _ = file:delete(Path),
    Result.

format_reason(Reason) ->
    unicode:characters_to_binary(io_lib:format("~p", [Reason])).
