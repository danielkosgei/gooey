%% Runs *inside* the same BEAM node as a deployed release - not
%% control-plane's own node. `control_plane/hot_upgrade.gleam` compiles
%% this file (plain `erlc`, zero deps beyond OTP stdlib: gen_tcp,
%% erl_tar, release_handler, application) and stages it into *every*
%% release's own shipment, at `gooey_agent/ebin/` alongside the
%% tenant's own `<app>/ebin` directories - see `stage_guest_agent/1`'s
%% own doc comment for why that specific path rides along on
%% entrypoint.sh's existing `-pa "$BASE"/*/ebin` glob for free, with
%% the sole entrypoint.sh edit being prepending
%% `gooey_upgrade_agent:start(), ` to its `-eval` argument (also done
%% by `stage_guest_agent/1`).
%%
%% Listens on a fixed TCP port (`?PORT`) reachable at the guest's own
%% point-to-point IP - node-agent's `network::tap_addresses` (see
%% node-agent/src/network.rs) already puts node-agent on the same local
%% link as every VM it starts, no WireGuard mesh routing needed, since
%% node-agent and the VM always share one host - for a single, simple,
%% line-based protocol node-agent (plain Rust, never joins distributed
%% Erlang - see node-agent/docs/design.md §1a) can drive without any
%% Erlang-aware client:
%%
%%   HOTUPGRADE <name> <current_vsn> <new_vsn> <package_len>\n
%%   <package_len bytes: a gzip tar - start.{rel,boot,script}, relup, apps/<app>-<vsn>/ebin/*>
%%
%% and replies with exactly one line:
%%
%%   OK <new_vsn>\n
%%   FAILED <reason, with any newlines flattened to spaces>\n
%%
%% This node was never booted via `-boot` (entrypoint.sh just does
%% `erl -pa ... -eval ... -noshell` - see build-rootfs.sh), so
%% `release_handler` has no idea a "current release" exists at all
%% until told - `ensure_release_handler_ready/3` bootstraps that
%% registration from the live node's own `application:which_applications/0`
%% via `release_handler:create_RELEASES/4`, the exact primitive OTP
%% documents for "I started the node some other way but want
%% release_handler to work anyway." Everything after that - unpacking,
%% installing, making permanent - is a real, unmodified
%% `release_handler` call; `install_release/2` is what actually
%% performs the hot code swap (`code:load_binary`/`sys:change_code`,
%% driven by the `relup` instructions), and its own built-in
%% revert-on-failed-install behaviour is what gives this the "abort and
%% revert to the old release" safety net the task brief asks for, with
%% no extra logic needed here.
%%
%% **Four things confirmed only by running real `release_handler` code
%% against a real node, not assumed from the docs - see
%% docs/hot-upgrade-deploy.md for the full story - each one a real bug
%% in an earlier version of this file until it was fixed**:
%%
%%   1. `release_handler`'s own gen_server determines "what's the
%%      current permanent release" by reading the `RELEASES` file
%%      *once*, at its own startup - not from whatever arguments
%%      `create_RELEASES/4` happens to be called with later, and not
%%      re-read on demand. See `ensure_release_handler_ready/3`'s own
%%      doc comment for the full story and why `start/0` deliberately
%%      does *not* start `sasl` itself.
%%   2. `create_RELEASES/4` and `set_unpacked/2` both *unconditionally*
%%      append `App-Vsn` to whatever `Dir` their `AppDirs` entries
%%      give - the `Dir` they want is the *parent* of `App-Vsn/ebin`,
%%      not the app's own directory. Fine for a real OTP app (`kernel`/
%%      `stdlib`/`sasl` already live at `.../lib/App-Vsn`, so their own
%%      parent is exactly right) but wrong for gleam's own shipment
%%      layout (`<app>/ebin`, no `-Vsn` suffix at all) - `current_app_dir/2`
%%      works around this for the *current* release by copying such an
%%      app's real ebin into a conventionally-named directory once
%%      (not a symlink: this file also runs, and is tested, on a
%%      Windows dev sandbox where an unprivileged symlink isn't a safe
%%      assumption - Linux, this agent's real deployment target, would
%%      have been fine either way). The *new* release doesn't need this
%%      workaround at all: `hot_upgrade.gleam`'s own packaging already
%%      lays every app out as `apps/<app>-<vsn>/ebin`, the convention
%%      `set_unpacked` wants directly.
%%   3. `install_release/2` looks for `relup` at
%%      `<releases_dir>/<NewVsn>/relup` - confirmed by reading
%%      `release_handler`'s own decompiled `do_get_rh_script/4`
%%      (`beam_lib:chunks(code:which(release_handler), [abstract_code])`
%%      plus `erl_prettypr`, the same technique `hotupgrade.gleam`'s own
%%      `beam_analysis.erl` uses): it first tries `RelDir/ToVsn/relup`
%%      as an upgrade-shaped relup (`{ToVsn, UpFromList, _}` - exactly
%%      what `systools:make_relup` produces), and only falls back to
%%      `RelDir/CurrentVsn/relup` as a *downgrade*-shaped one
%%      (`{CurrentVsn, _, DownToList}`) if the first isn't found -
%%      copying a real, `systools`-generated (upgrade-shaped) relup to
%%      the *current* version's directory instead throws
%%      `{bad_relup_file, _}`, a real failure this file hit for real
%%      before landing on this fix, not a hypothetical one.
-module(gooey_upgrade_agent).
-export([start/0, port/0]).

-define(PORT, 4499).

port() -> ?PORT.

%% Idempotent-ish: safe to call once at boot. Returns `{ok, Pid}` of the
%% accept-loop process (unsupervised - a crash here just means no
%% further hot upgrades land until the next deploy, not a reason to
%% take the tenant release down with it). Deliberately does **not**
%% start `sasl` here - see `ensure_release_handler_ready/3`'s own doc
%% comment for why that has to wait for the first hot-upgrade request.
start() ->
    Pid = spawn(fun listen/0),
    catch unregister(?MODULE),
    register(?MODULE, Pid),
    {ok, Pid}.

listen() ->
    case gen_tcp:listen(?PORT, [binary, {packet, line}, {active, false}, {reuseaddr, true}]) of
        {ok, Socket} -> accept_loop(Socket);
        {error, Reason} ->
            error_logger:error_msg("gooey_upgrade_agent: listen failed: ~p~n", [Reason])
    end.

accept_loop(Socket) ->
    case gen_tcp:accept(Socket) of
        {ok, Conn} ->
            spawn(fun() -> handle(Conn) end),
            accept_loop(Socket);
        {error, _Reason} ->
            accept_loop(Socket)
    end.

handle(Conn) ->
    Reply = case gen_tcp:recv(Conn, 0) of
        {ok, HeaderLine} ->
            case parse_header(HeaderLine) of
                {ok, Name, CurrentVsn, NewVsn, PackageLen} ->
                    inet:setopts(Conn, [{packet, raw}]),
                    case gen_tcp:recv(Conn, PackageLen) of
                        {ok, PackageBytes} ->
                            try
                                do_upgrade(Name, CurrentVsn, NewVsn, PackageBytes)
                            catch
                                Class:Reason:Stack ->
                                    {failed, {Class, Reason, Stack}}
                            end;
                        {error, RecvReason} ->
                            {failed, {recv_package_failed, RecvReason}}
                    end;
                {error, ParseReason} ->
                    {failed, ParseReason}
            end;
        {error, RecvReason} ->
            {failed, {recv_header_failed, RecvReason}}
    end,
    send_reply(Conn, Reply),
    gen_tcp:close(Conn).

%% `<name> <current_vsn> <new_vsn> <package_len>` - space-separated,
%% deliberately not JSON: node-agent (the only client) is plain Rust
%% with no JSON dependency of its own reason to add just for this, and
%% every field here is already whitespace-free (a release name/version
%% string, an integer).
parse_header(Line) ->
    Trimmed = string:trim(binary_to_list(Line)),
    case string:split(Trimmed, " ", all) of
        ["HOTUPGRADE", Name, CurrentVsn, NewVsn, LenStr] ->
            case string:to_integer(LenStr) of
                {Len, []} when Len >= 0 -> {ok, Name, CurrentVsn, NewVsn, Len};
                _ -> {error, bad_package_length}
            end;
        _ -> {error, malformed_header}
    end.

do_upgrade(Name, CurrentVsn, NewVsn, PackageBytes) ->
    WorkDir = filename:join([root_dir(), "versions", NewVsn]),
    ok = filelib:ensure_dir(filename:join(WorkDir, "x")),
    TarPath = filename:join(WorkDir, "package.tar.gz"),
    ok = file:write_file(TarPath, PackageBytes),
    ok = erl_tar:extract(TarPath, [{cwd, WorkDir}, compressed]),

    ReleasesDir = filename:join(root_dir(), "releases"),
    ok = ensure_release_handler_ready(Name, CurrentVsn, ReleasesDir),

    %% `relup` belongs at the *new* version's own release directory -
    %% see this module's own doc comment, point 3: confirmed by reading
    %% `release_handler`'s own decompiled `do_get_rh_script/4`
    %% (`Relup = filename:join([RelDir, ToVsn, "relup"])`), not guessed.
    NewReleaseDir = filename:join(ReleasesDir, NewVsn),
    ok = filelib:ensure_dir(filename:join(NewReleaseDir, "x")),
    {ok, _} = file:copy(filename:join(WorkDir, "relup"), filename:join(NewReleaseDir, "relup")),
    %% `install_release/2` also wants a boot script at the fixed name
    %% `start.boot` in the new version's own release directory -
    %% `hot_upgrade.gleam`'s own packaging already names the `.rel`/
    %% `.boot`/`.script` it generates `start.*` for exactly this
    %% reason (see that module's own `package_upgrade/5`).
    {ok, _} = file:copy(filename:join(WorkDir, "start.boot"), filename:join(NewReleaseDir, "start.boot")),

    NewRelFile = filename:join(WorkDir, "start.rel"),
    NewAppDirs = app_dirs_from_package(WorkDir),

    case release_handler:set_unpacked(NewRelFile, NewAppDirs) of
        {ok, _Vsn} -> install_and_permanent(NewVsn);
        {error, SetUnpackedReason} -> {failed, {set_unpacked_failed, SetUnpackedReason}}
    end.

install_and_permanent(NewVsn) ->
    case release_handler:install_release(NewVsn, [{update_paths, true}]) of
        {ok, _OtherVsn, _Desc} ->
            case release_handler:make_permanent(NewVsn) of
                ok -> {ok, NewVsn};
                {error, PermReason} -> {failed, {make_permanent_failed, PermReason}}
            end;
        {error, InstallReason} ->
            {failed, {install_release_failed, InstallReason}}
    end.

%% Bootstraps `release_handler`'s own bookkeeping for the release this
%% node is *already* running, using the live node's actual application
%% list/versions/code paths as the source of truth - this node was
%% never booted via `-boot`, so there is nothing for `release_handler`
%% to already know about otherwise.
%%
%% **Ordering confirmed only by running this against a real node, not
%% assumed** - see this module's own doc comment, point 1:
%% `release_handler`'s gen_server determines "what's the current
%% permanent release" by reading the `RELEASES` file *once*, at its own
%% startup, not on every call - starting `sasl` first and calling
%% `create_RELEASES/4` afterward leaves it thinking the release is
%% whatever bare `erlang:system_info(otp_release)` bootstrap value it
%% saw with no `RELEASES` file yet (this OTP install's own version,
%% "29" - a real, confusing failure mode, not a hypothetical one), and
%% writing a `RELEASES` file to disk afterward doesn't make an
%% already-running gen_server re-read it. The file must exist *before*
%% `sasl` (and therefore `release_handler`) ever starts - so this
%% writes it (via `create_RELEASES`, which itself needs no running
%% `sasl`) first, and only starts `sasl` once that's done. A no-op on
%% every call after the first (`sasl_started/0`) - once `release_handler`
%% is up, it correctly tracks its own current/permanent version on its
%% own for every later hot upgrade; calling `create_RELEASES` again
%% would be wrong, not just redundant.
ensure_release_handler_ready(Name, CurrentVsn, ReleasesDir) ->
    case sasl_started() of
        true ->
            ok;
        false ->
            ok = filelib:ensure_dir(filename:join(ReleasesDir, "x")),
            RelFile = write_current_rel_file(Name, CurrentVsn),
            AppDirs = current_app_dirs(),
            case release_handler:create_RELEASES(root_dir(), ReleasesDir, RelFile, AppDirs) of
                ok -> ok;
                {error, Reason} -> throw({create_releases_failed, Reason})
            end,
            ok = application:load(sasl),
            ok = application:set_env(sasl, releases_dir, ReleasesDir),
            {ok, _} = application:ensure_all_started(sasl),
            ok
    end.

sasl_started() ->
    lists:keymember(sasl, 1, application:which_applications()).

write_current_rel_file(Name, Vsn) ->
    Apps = [{App, app_vsn(App)} || {App, _Desc, _Vsn} <- application:which_applications()],
    ErtsVsn = erlang:system_info(version),
    Term = {release, {Name, Vsn}, {erts, ErtsVsn}, Apps},
    Path = filename:join([root_dir(), "tmp", "current-" ++ Vsn ++ ".rel"]),
    ok = filelib:ensure_dir(Path),
    ok = file:write_file(Path, io_lib:format("~p.~n", [Term])),
    Path.

current_app_dirs() ->
    LinkRoot = filename:join(root_dir(), "current-lib"),
    ok = filelib:ensure_dir(filename:join(LinkRoot, "x")),
    [current_app_dir(LinkRoot, App) || {App, _Desc, _Vsn} <- application:which_applications()].

%% See this module's own doc comment, point 2: `create_RELEASES/4`
%% wants `Dir` to already be the *parent* of a real `App-Vsn/ebin`
%% directory. A real OTP app (`kernel`/`stdlib`/`sasl`) already lives
%% at exactly that shape, so its own parent is correct as-is; gleam's
%% flat shipment layout (`<app>/ebin`, no version suffix) doesn't, so
%% this copies that app's real `ebin` into a conventionally-named
%% directory once (guarded so a second hot-upgrade attempt against the
%% same current version doesn't redo the copy).
current_app_dir(LinkRoot, App) ->
    Vsn = app_vsn(App),
    RealDir = app_real_dir(App),
    ExpectedName = atom_to_list(App) ++ "-" ++ Vsn,
    case filename:basename(RealDir) of
        ExpectedName ->
            {App, Vsn, filename:dirname(RealDir)};
        _ ->
            LinkPath = filename:join(LinkRoot, ExpectedName),
            case filelib:is_dir(LinkPath) of
                true -> ok;
                false -> ok = copy_tree(RealDir, LinkPath)
            end,
            {App, Vsn, LinkRoot}
    end.

copy_tree(Src, Dest) ->
    ok = filelib:ensure_dir(filename:join(Dest, "x")),
    {ok, Entries} = file:list_dir(Src),
    lists:foreach(fun(Entry) ->
        SrcPath = filename:join(Src, Entry),
        DestPath = filename:join(Dest, Entry),
        case filelib:is_dir(SrcPath) of
            true -> copy_tree(SrcPath, DestPath);
            false ->
                ok = filelib:ensure_dir(DestPath),
                {ok, _} = file:copy(SrcPath, DestPath)
        end
    end, Entries),
    ok.

app_vsn(App) ->
    case application:get_key(App, vsn) of
        {ok, Vsn} -> Vsn;
        undefined -> "0.0.0"
    end.

%% `code:lib_dir/1` resolves this correctly even for gleam's own
%% `<app>/ebin` shipment layout (no `-Vsn` suffix) - it searches the
%% actual code path for App's own entry rather than assuming the
%% conventional `App-Vsn` directory name. The `where_is_file` fallback
%% only matters for an app that was never added via a plain directory
%% (shouldn't happen for anything `which_applications/0` lists here,
%% kept defensive rather than assumed).
app_real_dir(App) ->
    case code:lib_dir(App) of
        {error, bad_name} ->
            case code:where_is_file(atom_to_list(App) ++ ".app") of
                non_existing -> throw({no_lib_dir, App});
                Path -> filename:dirname(filename:dirname(Path))
            end;
        Dir -> Dir
    end.

%% The package this module receives lays every app out at
%% `apps/<app>-<vsn>/ebin/*` (see `hot_upgrade.gleam`'s own
%% `package_upgrade/2`/`stage_app`) - the exact convention
%% `set_unpacked/2` wants directly (see this module's own doc comment,
%% point 2), one shared parent (`apps/`) for every app, no per-app
%% workaround needed the way `current_app_dir/2` needs one.
app_dirs_from_package(WorkDir) ->
    AppsDir = filename:join(WorkDir, "apps"),
    {ok, Entries} = file:list_dir(AppsDir),
    lists:filtermap(fun(AppVsnDir) ->
        EbinDir = filename:join([AppsDir, AppVsnDir, "ebin"]),
        case filelib:wildcard(filename:join(EbinDir, "*.app")) of
            [AppFile] ->
                case file:consult(AppFile) of
                    {ok, [{application, AppAtom, Props}]} ->
                        Vsn = proplists:get_value(vsn, Props, "0.0.0"),
                        {true, {AppAtom, Vsn, AppsDir}};
                    _ ->
                        false
                end;
            _ ->
                false
        end
    end, Entries).

root_dir() ->
    case os:getenv("GOOEY_RELEASE_ROOT") of
        false -> "/release";
        Dir -> Dir
    end.

send_reply(Conn, {ok, Vsn}) ->
    gen_tcp:send(Conn, ["OK ", Vsn, "\n"]);
send_reply(Conn, {failed, Reason}) ->
    Formatted = lists:flatten(io_lib:format("~p", [Reason])),
    Safe = re:replace(Formatted, "[\r\n]+", " ", [global, {return, list}]),
    gen_tcp:send(Conn, ["FAILED ", Safe, "\n"]).
