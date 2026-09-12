%% FFI backing for control_plane/build/tar_ffi.gleam. Deliberately a thin,
%% mechanical wrapper around erl_tar: every safety/policy decision (which
%% entry names or types are acceptable, size/count limits) lives in the
%% Gleam side (control_plane/build/ingest.gleam) so it's testable without
%% touching Erlang or the filesystem at all.
-module(control_plane_build_tar_ffi).
-export([list_entries/1, extract/2]).

%% {ok, [{Name :: binary(), Type :: regular | directory | symlink | other,
%%        Size :: integer()}]} | {error, binary()}
list_entries(Bytes) ->
    case erl_tar:table({binary, Bytes}, [verbose]) of
        {ok, Entries} ->
            {ok, [{to_binary(Name), classify(Type), Size}
                  || {Name, Type, Size, _MTime, _Mode, _Uid, _Gid} <- Entries]};
        {error, Reason} ->
            {error, format_reason(Reason)}
    end.

%% {ok, nil} | {error, binary()}
extract(Bytes, Cwd) ->
    CwdList = unicode:characters_to_list(Cwd),
    case erl_tar:extract({binary, Bytes}, [{cwd, CwdList}]) of
        ok -> {ok, nil};
        {error, Reason} -> {error, format_reason(Reason)}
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
