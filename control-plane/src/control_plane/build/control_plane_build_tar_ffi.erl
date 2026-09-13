%% FFI backing for control_plane/build/tar_ffi.gleam. Deliberately a thin,
%% mechanical wrapper around erl_tar: every safety/policy decision (which
%% entry names or types are acceptable, size/count limits) lives in the
%% Gleam side (control_plane/build/ingest.gleam) so it's testable without
%% touching Erlang or the filesystem at all.
-module(control_plane_build_tar_ffi).
-export([list_entries/1, extract/2, create_gzip/2]).

%% {ok, [{Name :: binary(), Type :: regular | directory | symlink | other,
%%        Size :: integer()}]} | {error, binary()}
list_entries(Bytes) ->
    case erl_tar:table({binary, Bytes}, [verbose] ++ compressed_opt(Bytes)) of
        {ok, Entries} ->
            {ok, [{to_binary(Name), classify(Type), Size}
                  || {Name, Type, Size, _MTime, _Mode, _Uid, _Gid} <- Entries]};
        {error, Reason} ->
            {error, format_reason(Reason)}
    end.

%% {ok, nil} | {error, binary()}
extract(Bytes, Cwd) ->
    CwdList = unicode:characters_to_list(Cwd),
    Opts = [{cwd, CwdList}] ++ compressed_opt(Bytes),
    case erl_tar:extract({binary, Bytes}, Opts) of
        ok -> {ok, nil};
        {error, Reason} -> {error, format_reason(Reason)}
    end.

%% erl_tar doesn't auto-detect gzip - [compressed] must be passed
%% explicitly, or reading a gzipped archive (e.g. what create_gzip/2
%% below produces) fails with an opaque {error, eof} instead of a
%% useful reason. Detecting it here means list_entries/extract work
%% transparently on either a plain user-uploaded tar (ingest.gleam's
%% case) or a gzip-compressed build artifact (orchestrate.gleam's),
%% rather than needing the caller to know or track which.
compressed_opt(<<16#1f, 16#8b, _/binary>>) -> [compressed];
compressed_opt(_) -> [].

%% {ok, nil} | {error, binary()}
%%
%% Lists SourceDir's own immediate children and adds each under its
%% bare name (not SourceDir itself, which would wrap everything in an
%% extra top-level directory entry) - erl_tar recursively includes a
%% listed directory's full contents, so this reproduces
%% `tar czf DestPath -C SourceDir .` without the "./" name prefix that
%% invocation leaves on every entry.
create_gzip(SourceDir, DestPath) ->
    SourceDirList = unicode:characters_to_list(SourceDir),
    case file:list_dir(SourceDirList) of
        {ok, Names} ->
            FileList = [{Name, filename:join(SourceDirList, Name)}
                        || Name <- Names],
            case erl_tar:create(unicode:characters_to_list(DestPath), FileList,
                                 [compressed]) of
                ok -> {ok, nil};
                {error, Reason} -> {error, format_reason(Reason)}
            end;
        {error, Reason} ->
            {error, format_reason(Reason)}
    end.

classify(regular) -> regular;
classify(directory) -> directory;
classify(symlink) -> symlink;
classify(_Other) -> other.

%% erl_tar has returned entry names as both charlists and binaries across
%% OTP versions/archive encodings - normalise either to a binary, which is
%% what a Gleam String is at the BEAM level.
to_binary(Name) when is_binary(Name) -> Name;
to_binary(Name) when is_list(Name) -> unicode:characters_to_binary(Name).

format_reason(Reason) ->
    unicode:characters_to_binary(io_lib:format("~p", [Reason])).
