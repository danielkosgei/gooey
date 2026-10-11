%% Tiny shims for `control_plane/certs/*`.
-module(control_plane_certs_glue).
-export([default_atom/0, identity/1, log_info/1, log_warning/1, log_error/1,
         inspect/1, owner/0, arguments/0]).

default_atom() -> default.
identity(X) -> X.

log_info(Message) -> logger:info("~ts", [Message]), nil.
log_warning(Message) -> logger:warning("~ts", [Message]), nil.
log_error(Message) -> logger:error("~ts", [Message]), nil.

inspect(Term) -> iolist_to_binary(io_lib:format("~0tp", [Term])).

%% Who holds a lease: this node and process, for whoever reads the row.
owner() ->
    iolist_to_binary([atom_to_list(node()), " ", pid_to_list(self())]).

%% Command-line arguments after `--`, as binaries.
arguments() -> [unicode:characters_to_binary(A) || A <- init:get_plain_arguments()].
