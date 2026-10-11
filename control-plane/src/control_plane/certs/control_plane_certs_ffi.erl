%% OTP-level helpers for `control_plane/certs/*`: domain normalisation,
%% sealing secrets at rest, and the DNS pre-checks done before ordering a
%% certificate.
-module(control_plane_certs_ffi).

-export([normalize/1, seal/3, unseal/3, resolve/2, caa_allows/4]).

%% ------------------------------------------------------------- names

%% Lowercase IDNA A-label (punycode) form, with STD3 hostname rules; a
%% leading `*.` (wildcard) is kept. `{error, Reason}` for anything that
%% isn't a valid DNS name.
normalize(Name0) ->
    Name = string:trim(unicode:characters_to_list(Name0)),
    {Prefix, Rest} = case Name of
        "*." ++ R -> {"*.", R};
        R -> {"", R}
    end,
    try idna:encode(string:trim(Rest, trailing, "."), [{uts46, true}, {std3_rules, true}]) of
        Ascii ->
            Full = Prefix ++ Ascii,
            Labels = string:split(Ascii, ".", all),
            if
                length(Full) > 253 -> {error, <<"name is longer than 253 characters">>};
                length(Labels) < 2 -> {error, <<"name needs at least two labels">>};
                true ->
                    case lists:all(fun(L) -> L =/= "" andalso length(L) =< 63 end, Labels) of
                        true -> {ok, list_to_binary(Full)};
                        false -> {error, <<"every label must be 1-63 characters">>}
                    end
            end
    catch
        _:_ -> {error, <<"not a valid domain name">>}
    end.

%% ------------------------------------------------------------ sealing

%% AES-256-GCM with a random 96-bit nonce. `Aad` binds the ciphertext to
%% where it belongs (the domain, or the ACME directory), so a sealed key
%% copied onto another row doesn't unseal. Format: version 1 byte, nonce,
%% tag, ciphertext.
seal(Key, Plain, Aad) when byte_size(Key) =:= 32 ->
    Nonce = crypto:strong_rand_bytes(12),
    {Cipher, Tag} = crypto:crypto_one_time_aead(aes_256_gcm, Key, Nonce, Plain, Aad, 16, true),
    <<1, Nonce/binary, Tag/binary, Cipher/binary>>.

unseal(Key, <<1, Nonce:12/binary, Tag:16/binary, Cipher/binary>>, Aad) when byte_size(Key) =:= 32 ->
    case crypto:crypto_one_time_aead(aes_256_gcm, Key, Nonce, Cipher, Aad, Tag, false) of
        error -> {error, <<"cannot unseal: wrong key, or sealed for something else">>};
        Plain -> {ok, Plain}
    end;
unseal(_, _, _) ->
    {error, <<"cannot unseal: not a sealed value">>}.

%% --------------------------------------------------------------- DNS

%% A and AAAA addresses for `Name`, as strings. `Nameserver` is `default`
%% (the system resolver) or `{Host, Port}` (tests: Pebble's DNS).
resolve(Name, Nameserver) ->
    Opts = ns_opts(Nameserver),
    N = binary_to_list(Name),
    V4 = [inet:ntoa(A) || A <- inet_res:lookup(N, in, a, Opts)],
    V6 = [inet:ntoa(A) || A <- inet_res:lookup(N, in, aaaa, Opts)],
    [list_to_binary(A) || A <- V4 ++ V6].

%% RFC 8659: the closest CAA record set up the tree from `Name` decides.
%% No set anywhere - any CA may issue. Otherwise one of the `issue` (or
%% `issuewild`, for a wildcard) records must name one of `CaIds`. Returns
%% `ok` or `{error, Reason}`.
caa_allows(Name, Wildcard, CaIds, Nameserver) ->
    Opts = ns_opts(Nameserver),
    Labels = string:split(binary_to_list(Name), ".", all),
    case closest_caa(Labels, Opts) of
        none -> {ok, nil};
        {SetName, Records} ->
            Tag = case Wildcard of true -> "issuewild"; false -> "issue" end,
            Relevant = case [V || {_, T, V} <- Records, string:lowercase(T) =:= Tag] of
                [] when Wildcard -> [V || {_, T, V} <- Records, string:lowercase(T) =:= "issue"];
                L -> L
            end,
            Issuers = [string:trim(hd(string:split(V, ";"))) || V <- Relevant],
            Allowed = [binary_to_list(C) || C <- CaIds],
            case Relevant =:= [] orelse lists:any(fun(I) -> lists:member(I, Allowed) end, Issuers) of
                true -> {ok, nil};
                false ->
                    {error, iolist_to_binary(io_lib:format(
                        "CAA records on ~s only allow ~s to issue certificates, not ~s",
                        [SetName, lists:join(", ", [I || I <- Issuers, I =/= ""] ++ none_if_empty(Issuers)),
                         lists:join(", ", Allowed)]))}
            end
    end.

none_if_empty(Issuers) ->
    case [I || I <- Issuers, I =/= ""] of [] -> ["no CA at all"]; _ -> [] end.

closest_caa([_TopLevel], _Opts) -> none;
closest_caa([_ | Parent] = Labels, Opts) ->
    Name = lists:join(".", Labels),
    case inet_res:lookup(lists:flatten(Name), in, caa, Opts) of
        [] -> closest_caa(Parent, Opts);
        Records -> {lists:flatten(Name), [normalize_caa(R) || R <- Records]}
    end.

normalize_caa({Flags, Tag, Value}) -> {Flags, to_list(Tag), to_list(Value)}.

to_list(B) when is_binary(B) -> binary_to_list(B);
to_list(L) -> L.

ns_opts(default) -> [];
ns_opts({Host, Port}) ->
    {ok, Ip} = inet:parse_address(binary_to_list(Host)),
    [{nameservers, [{Ip, Port}]}].
