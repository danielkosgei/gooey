%% The edge's caches, in ETS so every connection reads them without a
%% message round trip: certificates (served from `sni/1`, the TLS
%% listener's `sni_fun`), HTTP-01 answers, and where each host's requests
%% go. This process only owns the tables; whoever learns something
%% (`edge_proxy_control`, `edge_proxy_routes`) writes it straight in.
%%
%% It also makes the default certificate: self-signed, for no real name,
%% generated at boot - what a client gets when it asks for a name the edge
%% has no certificate for (or asks for none). Never another customer's.
-module(edge_proxy_store).
-behaviour(gen_server).

-export([start_link/0, sni/1, has_cert/1, put_cert/3, remove_cert/1, replace_certs/1,
         cert_domains/0, cert_der/1, default_certs_keys/0,
         put_challenge/2, remove_challenge/1, replace_challenges/1, challenge/1,
         cached_route/1, cache_route/3, forget_routes/0,
         gateway/0, set_gateway/1, clear_gateway/0]).
-export([init/1, handle_call/3, handle_cast/2]).

-define(CERTS, edge_proxy_certs).
-define(CHALLENGES, edge_proxy_challenges).
-define(ROUTES, edge_proxy_routes).
-define(META, edge_proxy_meta).

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

init([]) ->
    Opts = [named_table, public, set, {read_concurrency, true}],
    ets:new(?CERTS, Opts),
    ets:new(?CHALLENGES, Opts),
    ets:new(?ROUTES, Opts),
    ets:new(?META, Opts),
    #{cert := Der, key := Key} =
        public_key:pkix_test_root_cert("gooey edge default", [{key, {namedCurve, secp256r1}}, {digest, sha256}]),
    ets:insert(?META, {default, #{cert => Der,
                                  key => {'ECPrivateKey', public_key:der_encode('ECPrivateKey', Key)}}}),
    {ok, nil}.

handle_call(_, _, State) -> {reply, ok, State}.
handle_cast(_, State) -> {noreply, State}.

%% ------------------------------------------------------- certificates

%% The `sni_fun`: an ETS lookup and nothing else - it runs inside every
%% handshake, so it must never block, and it never causes issuance: a
%% name with no certificate here gets the default one (`[]` keeps the
%% listener's own options).
sni(ServerName) ->
    case lookup(name(ServerName)) of
        {ok, Opts} -> Opts;
        error -> []
    end.

%% Whether a real certificate covers `Name` - i.e. whether `sni/1` served
%% one rather than the default.
has_cert(undefined) -> false;
has_cert(Name) -> lookup(name(Name)) =/= error.

%% Exact name first, then the wildcard one level up (`*.gooey.app` covers
%% `shop.gooey.app`, never `a.shop.gooey.app`).
lookup(<<>>) -> error;
lookup(Name) ->
    case ets:lookup(?CERTS, Name) of
        [{_, Opts, _}] -> {ok, Opts};
        [] ->
            case binary:split(Name, <<".">>) of
                [_, Parent] ->
                    case binary:match(Parent, <<".">>) of
                        nomatch -> error;
                        _ ->
                            case ets:lookup(?CERTS, <<"*.", Parent/binary>>) of
                                [{_, Opts, _}] -> {ok, Opts};
                                [] -> error
                            end
                    end;
                _ -> error
            end
    end.

%% Installs (or replaces) `Domain`'s certificate: from the next handshake
%% on, that's what is served. Connections already open keep theirs.
put_cert(Domain, ChainPem, KeyDer) ->
    case ssl_opts(ChainPem, KeyDer) of
        {ok, Opts, Certs} ->
            ets:insert(?CERTS, {name(Domain), Opts, Certs}),
            ok;
        {error, _} = E -> E
    end.

remove_cert(Domain) ->
    ets:delete(?CERTS, name(Domain)),
    ok.

%% A snapshot from the control plane: exactly these, nothing else. Puts
%% before deletes, so a name being kept is never briefly missing.
replace_certs(Certs) ->
    Keep = [begin put_cert(D, C, K), name(D) end || {D, C, K} <- Certs],
    [ets:delete(?CERTS, D) || D <- cert_domains(), not lists:member(D, Keep)],
    ok.

cert_domains() ->
    [D || {D, _, _} <- ets:tab2list(?CERTS)].

%% The leaf certificate (DER) served for `Domain`, for tests and status.
cert_der(Domain) ->
    case ets:lookup(?CERTS, name(Domain)) of
        [{_, _, [Leaf | _]}] -> {ok, Leaf};
        _ -> {error, nil}
    end.

default_certs_keys() ->
    [{_, Default}] = ets:lookup(?META, default),
    [Default].

ssl_opts(ChainPem, KeyDer) ->
    try
        Certs = [Der || {'Certificate', Der, not_encrypted} <- public_key:pem_decode(ChainPem)],
        Certs =/= [] orelse throw(no_certificates),
        Key = key(KeyDer),
        {ok, [{certs_keys, [#{cert => Certs, key => Key}]}], Certs}
    catch
        _:Reason -> {error, Reason}
    end.

key(Der) ->
    try public_key:der_decode('ECPrivateKey', Der) of
        _ -> {'ECPrivateKey', Der}
    catch
        _:_ ->
            _ = public_key:der_decode('PrivateKeyInfo', Der),
            {'PrivateKeyInfo', Der}
    end.

%% --------------------------------------------------------- challenges

put_challenge(Token, KeyAuth) -> ets:insert(?CHALLENGES, {Token, KeyAuth}), ok.
remove_challenge(Token) -> ets:delete(?CHALLENGES, Token), ok.

replace_challenges(Challenges) ->
    ets:delete_all_objects(?CHALLENGES),
    ets:insert(?CHALLENGES, Challenges),
    ok.

challenge(Token) ->
    case ets:lookup(?CHALLENGES, Token) of
        [{_, KeyAuth}] -> {ok, KeyAuth};
        [] -> {error, nil}
    end.

%% ------------------------------------------------------------- routes

cached_route(Host) ->
    Now = erlang:monotonic_time(millisecond),
    case ets:lookup(?ROUTES, Host) of
        [{_, Upstream, Until}] when Until > Now -> {ok, Upstream};
        _ -> {error, nil}
    end.

cache_route(Host, Upstream, TtlMs) ->
    ets:insert(?ROUTES, {Host, Upstream, erlang:monotonic_time(millisecond) + TtlMs}),
    ok.

forget_routes() -> ets:delete_all_objects(?ROUTES), ok.

%% ------------------------------------------------------------ gateway

%% The control-plane gateway process this edge is subscribed to.
gateway() ->
    case ets:lookup(?META, gateway) of
        [{_, Pid}] -> {ok, Pid};
        [] -> {error, nil}
    end.

set_gateway(Pid) -> ets:insert(?META, {gateway, Pid}), ok.
clear_gateway() -> ets:delete(?META, gateway), ok.

%% ------------------------------------------------------------ helpers

name(Name) when is_list(Name) -> name(unicode:characters_to_binary(Name));
name(Name) when is_binary(Name) -> string:lowercase(string:trim(Name, trailing, "."));
name(_) -> <<>>.
