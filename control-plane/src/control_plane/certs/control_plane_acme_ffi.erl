%% A thin ACME (RFC 8555) client: just what certificate issuance and
%% renewal need, on OTP's own `httpc`, `public_key`, `crypto` and `json`.
%% No maintained Erlang ACME library covers RFC 8555 plus ARI (RFC 9773),
%% and the protocol surface used here is small.
%%
%% Requests are JWS-signed with the account's P-256 key (ES256): the first
%% one (new account) carries the public key as `jwk`, every later one the
%% account URL as `kid`. Every POST needs a fresh nonce (`Replay-Nonce`
%% from the previous response, or newNonce); a `badNonce` error is retried
%% with the nonce that came with it, up to `?BAD_NONCE_RETRIES` times (a CA
%% may reject any nonce - Pebble rejects 5% on purpose).
%%
%% Everything returns `{ok, ...} | {error, Reason}` with `Reason` a binary
%% (`<<"<acme problem type>: <detail>">>` for ACME problem documents), so
%% the Gleam side gets plain strings to record and show.
-module(control_plane_acme_ffi).

-include_lib("public_key/include/public_key.hrl").

-export([
    generate_key/0, key_to_der/1, key_from_der/1, generate_key_der/0,
    open_account/4, obtain/6,
    open/2, register_account/3,
    new_order/2, get_order/2, get_authorization/2, respond_challenge/2,
    key_authorization/2, dns01_value/2,
    finalize/4, download_certificate/2,
    renewal_window/2, certificate_info/1, verify_chain/3
]).

-define(BAD_NONCE_RETRIES, 3).
-define(JOSE, "application/jose+json").

%% --------------------------------------------------------------- keys

%% A new P-256 private key (account keys and certificate keys alike).
generate_key() ->
    public_key:generate_key({namedCurve, secp256r1}).

key_to_der(Key) ->
    public_key:der_encode('ECPrivateKey', Key).

key_from_der(Der) ->
    try {ok, public_key:der_decode('ECPrivateKey', Der)}
    catch _:_ -> {error, <<"not a DER-encoded EC private key">>}
    end.

generate_key_der() -> key_to_der(generate_key()).

%% ------------------------------------------------------------ session

%% `Session` is a map: the directory, the CA trust to verify the ACME
%% server with, and (after `register_account/3`) the account key and URL.
%% `Trust` is `default` (the OS trust store - production and staging) or a
%% path to a PEM bundle (Pebble's test CA).
open(DirectoryUrl, Trust) ->
    ensure_started(),
    Session0 = #{trust => Trust, nonce => undefined},
    case request(Session0, get, binary_to_list(DirectoryUrl), [], undefined) of
        {ok, 200, _, Body} -> {ok, Session0#{directory => decode(Body)}};
        {ok, Status, _, Body} -> {error, problem(Status, Body)};
        {error, Reason} -> {error, Reason}
    end.

%% Creates the account, or finds the existing one for this key (ACME
%% returns 200 for an existing account, 201 for a new one).
register_account(Session0, Key, Contact) ->
    Payload = #{<<"termsOfServiceAgreed">> => true,
                <<"contact">> => [<<"mailto:", C/binary>> || C <- Contact]},
    Session = Session0#{key => Key},
    case post(Session, url(Session, <<"newAccount">>), Payload, jwk) of
        {ok, Status, Headers, _Body, Session1} when Status =:= 200; Status =:= 201 ->
            case header("location", Headers) of
                undefined -> {error, <<"newAccount: no Location header">>};
                Kid -> {ok, Session1#{kid => Kid}}
            end;
        {ok, Status, _, Body, _} -> {error, problem(Status, Body)};
        {error, Reason} -> {error, Reason}
    end.

%% ------------------------------------------------------------- orders

%% `Domains` are already-normalised (lowercase, punycode) names; a
%% wildcard is `<<"*.example.com">>`. Returns `{ok, OrderUrl, Order, S}`.
new_order(Session, Domains) ->
    Payload = #{<<"identifiers">> =>
                    [#{<<"type">> => <<"dns">>, <<"value">> => D} || D <- Domains]},
    case post(Session, url(Session, <<"newOrder">>), Payload, kid) of
        {ok, 201, Headers, Body, S} -> {ok, header("location", Headers), decode(Body), S};
        {ok, Status, _, Body, _} -> {error, problem(Status, Body)};
        {error, Reason} -> {error, Reason}
    end.

get_order(Session, OrderUrl) -> post_as_get(Session, OrderUrl).

get_authorization(Session, AuthzUrl) -> post_as_get(Session, AuthzUrl).

%% Tells the server the challenge is ready to be validated.
respond_challenge(Session, ChallengeUrl) ->
    case post(Session, ChallengeUrl, #{}, kid) of
        {ok, 200, _, Body, S} -> {ok, decode(Body), S};
        {ok, Status, _, Body, _} -> {error, problem(Status, Body)};
        {error, Reason} -> {error, Reason}
    end.

%% `<token>.<base64url(SHA-256 JWK thumbprint)>` - served as-is for
%% HTTP-01.
key_authorization(Session, Token) ->
    #{key := Key} = Session,
    <<Token/binary, ".", (thumbprint(Key))/binary>>.

%% The TXT record value for DNS-01.
dns01_value(Session, Token) ->
    b64(crypto:hash(sha256, key_authorization(Session, Token))).

%% Submits the CSR for `Domains`, signed with `CertKey`.
finalize(Session, FinalizeUrl, Domains, CertKey) ->
    Csr = csr(Domains, CertKey),
    case post(Session, FinalizeUrl, #{<<"csr">> => b64(Csr)}, kid) of
        {ok, 200, _, Body, S} -> {ok, decode(Body), S};
        {ok, Status, _, Body, _} -> {error, problem(Status, Body)};
        {error, Reason} -> {error, Reason}
    end.

%% The issued chain as PEM (leaf first).
download_certificate(Session, CertUrl) ->
    case post(Session, CertUrl, <<>>, kid, [{"accept", "application/pem-certificate-chain"}]) of
        {ok, 200, _, Body, S} -> {ok, Body, S};
        {ok, Status, _, Body, _} -> {error, problem(Status, Body)};
        {error, Reason} -> {error, Reason}
    end.

post_as_get(Session, Url) ->
    case post(Session, Url, <<>>, kid) of
        {ok, 200, _, Body, S} -> {ok, decode(Body), S};
        {ok, Status, _, Body, _} -> {error, problem(Status, Body)};
        {error, Reason} -> {error, Reason}
    end.

%% ----------------------------------------------------- whole flows

%% Opens the directory and registers (or finds) the account for `KeyDer`:
%% `{ok, {Session, AccountUrl}}`. newAccount is idempotent for a known
%% key, so this is safe to call before every order.
open_account(DirectoryUrl, Trust, KeyDer, Contact) ->
    case key_from_der(KeyDer) of
        {error, _} = E -> E;
        {ok, Key} ->
            case open(DirectoryUrl, Trust) of
                {error, _} = E -> E;
                {ok, S0} ->
                    case register_account(S0, Key, Contact) of
                        {ok, S1} -> {ok, {S1, maps:get(kid, S1)}};
                        {error, _} = E -> E
                    end
            end
    end.

%% One order for `Domains`, start to finish: `{ok, {ChainPem, CertKeyDer}}`.
%%
%% Each pending authorization gets an HTTP-01 challenge, or DNS-01 for a
%% wildcard. `Present(Type, Domain, Token, Value)` makes it answerable
%% (`Value`: the key authorization for HTTP-01, the TXT value for DNS-01)
%% and must return `{ok, _}` or `{error, Reason}`; `Cleanup(Type, Domain,
%% Token, Value)` undoes it afterwards, whatever happened. The chain is
%% checked against the domains and the new key before it is returned.
obtain(Session0, Domains, Present, Cleanup, PollMs, TimeoutMs) ->
    Deadline = erlang:monotonic_time(millisecond) + TimeoutMs,
    case new_order(Session0, Domains) of
        {error, _} = E -> E;
        {ok, OrderUrl, Order, S1} ->
            case authorize(S1, maps:get(<<"authorizations">>, Order), Present, PollMs, Deadline) of
                {error, Reason, Presented} ->
                    cleanup(Cleanup, Presented),
                    {error, Reason};
                {ok, S2, Presented} ->
                    cleanup(Cleanup, Presented),
                    issue(S2, OrderUrl, maps:get(<<"finalize">>, Order), Domains, PollMs, Deadline)
            end
    end.

%% Presents every challenge first, then tells the CA - so it can validate
%% them in parallel - and waits for every authorization.
authorize(Session, AuthzUrls, Present, PollMs, Deadline) ->
    case present_all(Session, AuthzUrls, Present, []) of
        {error, Reason, Presented} -> {error, Reason, Presented};
        {ok, S, Pending, Presented} ->
            case respond_all(S, Pending) of
                {error, Reason} -> {error, Reason, Presented};
                {ok, S1} ->
                    case wait_all(S1, [U || {U, _} <- Pending], PollMs, Deadline) of
                        {ok, S2} -> {ok, S2, Presented};
                        {error, Reason} -> {error, Reason, Presented}
                    end
            end
    end.

present_all(S, [], _Present, Acc) ->
    {ok, S, [P || {P, _} <- Acc], [Pr || {_, Pr} <- Acc]};
present_all(S0, [Url | Rest], Present, Acc) ->
    Presented = [Pr || {_, Pr} <- Acc],
    case get_authorization(S0, Url) of
        {error, Reason} -> {error, Reason, Presented};
        {ok, #{<<"status">> := <<"valid">>}, S1} ->
            present_all(S1, Rest, Present, Acc);
        {ok, Authz, S1} ->
            Domain = maps:get(<<"value">>, maps:get(<<"identifier">>, Authz)),
            Wildcard = maps:get(<<"wildcard">>, Authz, false),
            Type = case Wildcard of true -> <<"dns-01">>; false -> <<"http-01">> end,
            case [C || C = #{<<"type">> := T} <- maps:get(<<"challenges">>, Authz), T =:= Type] of
                [] ->
                    {error, <<"the CA offered no ", Type/binary, " challenge for ", Domain/binary>>,
                     Presented};
                [Ch | _] ->
                    Token = maps:get(<<"token">>, Ch),
                    Value = case Type of
                        <<"http-01">> -> key_authorization(S1, Token);
                        <<"dns-01">> -> dns01_value(S1, Token)
                    end,
                    Name = case Wildcard of
                        true -> <<"*.", Domain/binary>>;
                        false -> Domain
                    end,
                    This = {Type, Name, Token, Value},
                    case Present(Type, Name, Token, Value) of
                        {ok, _} ->
                            present_all(S1, Rest, Present,
                                        [{{Url, maps:get(<<"url">>, Ch)}, This} | Acc]);
                        {error, Reason} ->
                            {error, Reason, Presented}
                    end
            end
    end.

respond_all(S, []) -> {ok, S};
respond_all(S0, [{_AuthzUrl, ChallengeUrl} | Rest]) ->
    case respond_challenge(S0, ChallengeUrl) of
        {ok, _, S1} -> respond_all(S1, Rest);
        {error, _} = E -> E
    end.

wait_all(S, [], _PollMs, _Deadline) -> {ok, S};
wait_all(S0, [Url | Rest] = All, PollMs, Deadline) ->
    case get_authorization(S0, Url) of
        {error, _} = E -> E;
        {ok, #{<<"status">> := <<"valid">>}, S1} -> wait_all(S1, Rest, PollMs, Deadline);
        {ok, #{<<"status">> := <<"pending">>}, S1} ->
            case erlang:monotonic_time(millisecond) > Deadline of
                true -> {error, <<"timed out waiting for the CA to validate the challenge">>};
                false -> timer:sleep(PollMs), wait_all(S1, All, PollMs, Deadline)
            end;
        {ok, Authz, _} -> {error, authz_failure(Authz)}
    end.

%% The CA's own reason for a failed authorization (`caa`, `connection`,
%% `unauthorized`, `dns` ...), so it can be shown as-is.
authz_failure(Authz) ->
    Errors = [E || #{<<"error">> := E} <- maps:get(<<"challenges">>, Authz, [])],
    case Errors of
        [#{<<"type">> := T} = E | _] -> <<T/binary, ": ", (maps:get(<<"detail">>, E, <<>>))/binary>>;
        _ -> <<"authorization ", (maps:get(<<"status">>, Authz, <<"failed">>))/binary>>
    end.

issue(S0, OrderUrl, FinalizeUrl, Domains, PollMs, Deadline) ->
    CertKey = generate_key(),
    case finalize(S0, FinalizeUrl, Domains, CertKey) of
        {error, _} = E -> E;
        {ok, _, S1} ->
            case wait_order(S1, OrderUrl, PollMs, Deadline) of
                {error, _} = E -> E;
                {ok, Order, S2} ->
                    case download_certificate(S2, maps:get(<<"certificate">>, Order)) of
                        {error, _} = E -> E;
                        {ok, Pem, _S3} ->
                            case verify_chain(Pem, Domains, CertKey) of
                                ok -> {ok, {Pem, key_to_der(CertKey)}};
                                {error, _} = E -> E
                            end
                    end
            end
    end.

wait_order(S0, OrderUrl, PollMs, Deadline) ->
    case get_order(S0, OrderUrl) of
        {error, _} = E -> E;
        {ok, #{<<"status">> := <<"valid">>} = Order, S1} -> {ok, Order, S1};
        {ok, #{<<"status">> := Status}, S1} when Status =:= <<"processing">>; Status =:= <<"ready">> ->
            case erlang:monotonic_time(millisecond) > Deadline of
                true -> {error, <<"timed out waiting for the CA to issue the certificate">>};
                false -> timer:sleep(PollMs), wait_order(S1, OrderUrl, PollMs, Deadline)
            end;
        {ok, Order, _} ->
            {error, <<"order ", (maps:get(<<"status">>, Order, <<"failed">>))/binary>>}
    end.

cleanup(Cleanup, Presented) ->
    lists:foreach(fun({Type, Name, Token, Value}) ->
        try Cleanup(Type, Name, Token, Value) catch _:_ -> ok end
    end, Presented).

%% -------------------------------------------------------- renewal info

%% ACME Renewal Info (RFC 9773): the CA's suggested renewal window for a
%% certificate, as `{ok, {StartUnix, EndUnix}}`, or `{error, unsupported}`
%% when the directory has no `renewalInfo` endpoint.
renewal_window(Session, ChainPem) ->
    case maps:get(<<"renewalInfo">>, maps:get(directory, Session), undefined) of
        undefined -> {error, unsupported};
        Base ->
            case ari_cert_id(ChainPem) of
                {error, _} = E -> E;
                {ok, CertId} ->
                    Url = binary_to_list(<<Base/binary, "/", CertId/binary>>),
                    case request(Session, get, Url, [], undefined) of
                        {ok, 200, _, Body} ->
                            #{<<"suggestedWindow">> := #{<<"start">> := S, <<"end">> := E}} = decode(Body),
                            {ok, {rfc3339_to_unix(S), rfc3339_to_unix(E)}};
                        {ok, Status, _, Body} -> {error, problem(Status, Body)};
                        {error, Reason} -> {error, Reason}
                    end
            end
    end.

%% `base64url(AKI keyIdentifier) "." base64url(serial)` (RFC 9773 §4.1).
ari_cert_id(ChainPem) ->
    case leaf(ChainPem) of
        {error, _} = E -> E;
        {ok, Der} ->
            #'OTPCertificate'{tbsCertificate = Tbs} = public_key:pkix_decode_cert(Der, otp),
            Serial = Tbs#'OTPTBSCertificate'.serialNumber,
            Exts = Tbs#'OTPTBSCertificate'.extensions,
            case [V || #'Extension'{extnID = ?'id-ce-authorityKeyIdentifier', extnValue = V} <- Exts] of
                [#'AuthorityKeyIdentifier'{keyIdentifier = KeyId}] when is_binary(KeyId) ->
                    {ok, <<(b64(KeyId))/binary, ".", (b64(serial_bytes(Serial)))/binary>>};
                _ -> {error, <<"certificate has no authority key identifier">>}
            end
    end.

serial_bytes(Serial) ->
    Bytes = binary:encode_unsigned(Serial),
    %% DER INTEGER encoding: a leading zero byte keeps it positive.
    case Bytes of
        <<1:1, _/bitstring>> -> <<0, Bytes/binary>>;
        _ -> Bytes
    end.

%% ------------------------------------------------------ certificates

%% `{ok, {NotBeforeUnix, NotAfterUnix, [DnsName]}}` for the chain's leaf.
certificate_info(ChainPem) ->
    case leaf(ChainPem) of
        {error, _} = E -> E;
        {ok, Der} ->
            #'OTPCertificate'{tbsCertificate = Tbs} = public_key:pkix_decode_cert(Der, otp),
            {'Validity', NB, NA} = Tbs#'OTPTBSCertificate'.validity,
            Names = [list_to_binary(N) || #'Extension'{extnID = ?'id-ce-subjectAltName', extnValue = Alts}
                                              <- Tbs#'OTPTBSCertificate'.extensions,
                                          {dNSName, N} <- Alts],
            {ok, {asn1_time_to_unix(NB), asn1_time_to_unix(NA), Names}}
    end.

%% Checks an issued chain before it's trusted: the leaf covers every
%% domain, matches `CertKey`, and is valid now. (Trust in the issuer comes
%% from having fetched it from the ACME server over verified TLS.)
verify_chain(ChainPem, Domains, CertKey) ->
    case certificate_info(ChainPem) of
        {error, _} = E -> E;
        {ok, {NotBefore, NotAfter, Names}} ->
            Now = erlang:system_time(second),
            {ok, LeafDer} = leaf(ChainPem),
            Missing = [D || D <- Domains, not lists:member(D, Names)],
            if
                Missing =/= [] -> {error, <<"certificate does not cover ", (join(Missing))/binary>>};
                NotBefore > Now + 300 -> {error, <<"certificate is not valid yet">>};
                NotAfter =< Now -> {error, <<"certificate has already expired">>};
                true ->
                    case matches_key(LeafDer, CertKey) of
                        true -> ok;
                        false -> {error, <<"certificate does not match its private key">>}
                    end
            end
    end.

matches_key(LeafDer, #'ECPrivateKey'{publicKey = Pub}) ->
    #'OTPCertificate'{tbsCertificate = Tbs} = public_key:pkix_decode_cert(LeafDer, otp),
    #'OTPSubjectPublicKeyInfo'{subjectPublicKey = #'ECPoint'{point = Point}} =
        Tbs#'OTPTBSCertificate'.subjectPublicKeyInfo,
    Point =:= Pub.

leaf(ChainPem) ->
    case [Der || {'Certificate', Der, not_encrypted} <- public_key:pem_decode(ChainPem)] of
        [Leaf | _] -> {ok, Leaf};
        [] -> {error, <<"no certificate in the chain">>}
    end.

%% ---------------------------------------------------------------- CSR

%% PKCS#10 request: subject CN = first domain, every domain as a SAN
%% (in an extensionRequest attribute).
csr([First | _] = Domains, #'ECPrivateKey'{publicKey = Pub} = Key) ->
    Subject = {rdnSequence, [[#'AttributeTypeAndValue'{
        type = ?'id-at-commonName',
        value = {utf8String, First}}]]},
    Spki = #'CertificationRequestInfo_subjectPKInfo'{
        algorithm = #'CertificationRequestInfo_subjectPKInfo_algorithm'{
            algorithm = ?'id-ecPublicKey',
            parameters = {asn1_OPENTYPE,
                          public_key:der_encode('EcpkParameters', {namedCurve, ?'secp256r1'})}},
        subjectPublicKey = Pub},
    SanExt = #'Extension'{
        extnID = ?'id-ce-subjectAltName', critical = false,
        extnValue = public_key:der_encode('SubjectAltName',
                                          [{dNSName, binary_to_list(D)} || D <- Domains])},
    ExtReq = #'CertificationRequestInfo_attributes_SETOF'{
        type = ?'pkcs-9-at-extensionRequest',
        values = [{asn1_OPENTYPE, public_key:der_encode('Extensions', [SanExt])}]},
    Info = #'CertificationRequestInfo'{
        version = v1, subject = Subject, subjectPKInfo = Spki, attributes = [ExtReq]},
    InfoDer = public_key:der_encode('CertificationRequestInfo', Info),
    Signature = public_key:sign(InfoDer, sha256, Key),
    public_key:der_encode('CertificationRequest', #'CertificationRequest'{
        certificationRequestInfo = Info,
        signatureAlgorithm = #'CertificationRequest_signatureAlgorithm'{
            algorithm = ?'ecdsa-with-SHA256'},
        signature = Signature}).

%% --------------------------------------------------------------- JWS

post(Session, Url, Payload, KeyId) -> post(Session, Url, Payload, KeyId, []).

post(Session, Url, Payload, KeyId, Extra) ->
    post(Session, Url, Payload, KeyId, Extra, ?BAD_NONCE_RETRIES).

post(Session0, Url, Payload, KeyId, Extra, RetriesLeft) ->
    case nonce(Session0) of
        {error, Reason} -> {error, Reason};
        {ok, Nonce, Session} ->
            Body = jws(Session, Url, Nonce, Payload, KeyId),
            case request(Session, post, binary_to_list(Url), Extra, Body) of
                {ok, Status, Headers, RespBody} ->
                    Next = Session#{nonce => header("replay-nonce", Headers)},
                    case Status =:= 400 andalso RetriesLeft > 0 andalso is_bad_nonce(RespBody) of
                        true -> post(Next, Url, Payload, KeyId, Extra, RetriesLeft - 1);
                        false -> {ok, Status, Headers, RespBody, Next}
                    end;
                {error, Reason} -> {error, Reason}
            end
    end.

nonce(#{nonce := Nonce} = Session) when is_binary(Nonce) ->
    {ok, Nonce, Session#{nonce => undefined}};
nonce(Session) ->
    case request(Session, head, binary_to_list(url(Session, <<"newNonce">>)), [], undefined) of
        {ok, _, Headers, _} ->
            case header("replay-nonce", Headers) of
                undefined -> {error, <<"newNonce: no Replay-Nonce header">>};
                Nonce -> {ok, Nonce, Session}
            end;
        {error, Reason} -> {error, Reason}
    end.

is_bad_nonce(Body) ->
    try decode(Body) of
        #{<<"type">> := <<"urn:ietf:params:acme:error:badNonce">>} -> true;
        _ -> false
    catch _:_ -> false
    end.

jws(Session, Url, Nonce, Payload, KeyId) ->
    #{key := Key} = Session,
    Auth = case KeyId of
        jwk -> #{<<"jwk">> => jwk(Key)};
        kid -> #{<<"kid">> => maps:get(kid, Session)}
    end,
    Protected = b64(encode(Auth#{<<"alg">> => <<"ES256">>, <<"nonce">> => Nonce, <<"url">> => Url})),
    PayloadB64 = case Payload of
        <<>> -> <<>>;                       % POST-as-GET
        _ -> b64(encode(Payload))
    end,
    Der = public_key:sign(<<Protected/binary, ".", PayloadB64/binary>>, sha256, Key),
    encode(#{<<"protected">> => Protected, <<"payload">> => PayloadB64,
             <<"signature">> => b64(der_to_raw_signature(Der))}).

%% JWS ES256 wants `R || S` (32 bytes each), not the DER ECDSA-Sig-Value.
der_to_raw_signature(Der) ->
    #'ECDSA-Sig-Value'{r = R, s = S} = public_key:der_decode('ECDSA-Sig-Value', Der),
    <<R:256, S:256>>.

jwk(#'ECPrivateKey'{publicKey = <<4, X:32/binary, Y:32/binary>>}) ->
    #{<<"kty">> => <<"EC">>, <<"crv">> => <<"P-256">>, <<"x">> => b64(X), <<"y">> => b64(Y)}.

%% RFC 7638: SHA-256 over the required members in lexicographic order.
thumbprint(Key) ->
    #{<<"x">> := X, <<"y">> := Y} = jwk(Key),
    b64(crypto:hash(sha256, <<"{\"crv\":\"P-256\",\"kty\":\"EC\",\"x\":\"", X/binary,
                              "\",\"y\":\"", Y/binary, "\"}">>)).

%% -------------------------------------------------------------- HTTP

request(Session, Method, Url, Extra, Body) ->
    Headers = [{"user-agent", "gooey-control-plane-acme"} | Extra],
    Req = case Body of
        undefined -> {Url, Headers};
        _ -> {Url, Headers, ?JOSE, Body}
    end,
    HttpOpts = [{timeout, 30000}, {connect_timeout, 10000},
                {ssl, ssl_opts(maps:get(trust, Session))}, {autoredirect, false}],
    case httpc:request(Method, Req, HttpOpts, [{body_format, binary}]) of
        {ok, {{_, Status, _}, RespHeaders, RespBody}} -> {ok, Status, RespHeaders, RespBody};
        {error, Reason} -> {error, iolist_to_binary(io_lib:format("~p", [Reason]))}
    end.

ssl_opts(default) ->
    [{verify, verify_peer}, {cacerts, public_key:cacerts_get()},
     {customize_hostname_check, [{match_fun, public_key:pkix_verify_hostname_match_fun(https)}]}];
ssl_opts(CaFile) when is_binary(CaFile) ->
    [{verify, verify_peer}, {cacertfile, binary_to_list(CaFile)},
     {customize_hostname_check, [{match_fun, public_key:pkix_verify_hostname_match_fun(https)}]}].

header(Name, Headers) ->
    case lists:keyfind(Name, 1, [{string:lowercase(K), V} || {K, V} <- Headers]) of
        {_, V} -> list_to_binary(V);
        false -> undefined
    end.

url(Session, Name) -> maps:get(Name, maps:get(directory, Session)).

problem(Status, Body) ->
    try decode(Body) of
        #{<<"type">> := Type} = P ->
            <<Type/binary, ": ", (maps:get(<<"detail">>, P, <<>>))/binary>>;
        _ -> <<"HTTP ", (integer_to_binary(Status))/binary>>
    catch _:_ -> <<"HTTP ", (integer_to_binary(Status))/binary>>
    end.

ensure_started() ->
    {ok, _} = application:ensure_all_started([inets, ssl]),
    ok.

%% ------------------------------------------------------------- utils

b64(Bin) -> base64:encode(Bin, #{mode => urlsafe, padding => false}).

encode(Term) -> iolist_to_binary(json:encode(Term)).

decode(Bin) -> json:decode(Bin).

join(Names) -> iolist_to_binary(lists:join(<<", ">>, Names)).

rfc3339_to_unix(Bin) -> calendar:rfc3339_to_system_time(binary_to_list(Bin), [{unit, second}]).

asn1_time_to_unix({utcTime, T}) -> asn1_time_to_unix(generalized(T, utc));
asn1_time_to_unix({generalTime, T}) -> asn1_time_to_unix(generalized(T, general));
asn1_time_to_unix({{Y, Mo, D}, {H, Mi, S}}) ->
    calendar:datetime_to_gregorian_seconds({{Y, Mo, D}, {H, Mi, S}}) - 62167219200.

generalized(T, utc) ->
    [Y1, Y2 | Rest] = T,
    YY = list_to_integer([Y1, Y2]),
    generalized(integer_to_list(if YY >= 50 -> 1900 + YY; true -> 2000 + YY end) ++ Rest, general);
generalized(T, general) ->
    {Y, Rest1} = lists:split(4, T),
    {Mo, Rest2} = lists:split(2, Rest1),
    {D, Rest3} = lists:split(2, Rest2),
    {H, Rest4} = lists:split(2, Rest3),
    {Mi, Rest5} = lists:split(2, Rest4),
    {S, _} = lists:split(2, Rest5),
    I = fun list_to_integer/1,
    {{I(Y), I(Mo), I(D)}, {I(H), I(Mi), I(S)}}.
