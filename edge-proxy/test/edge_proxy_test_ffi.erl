%% Test helpers: certificates, a whole edge on ephemeral ports, fake apps
%% (real HTTP/1.1 servers that say which app and instance answered), and
%% HTTP/1.1, HTTP/2 and WebSocket clients (gun) - real sockets throughout.
-module(edge_proxy_test_ffi).

-include_lib("public_key/include/public_key.hrl").

-export([sni_some/1, sni_none/0, certificate/1, fresh_store/0, put_cert/3, has_no_name/0, sni_leaf/1,
         suspend_store/0, resume_store/0, default_cn/0, leaf_cn/1,
         start_edge/1, stop_edge/1, edge_ports/0,
         push/1, install/3, install_group/5, table_targets/2, rr_reset/0,
         start_app/2, stop_app/1, app_connections/1, app_requests/1, upstream_request/1,
         set_app_mode/2,
         get/6, raw/3, open_conn/3, conn_get/3, conn_close/1, conn_cert/1, conn_alpn/1,
         tls_handshake/2, put_challenge/2, http_get/3,
         ws_open/5, ws_send/2, ws_recv/2, ws_close/1, ws_down/2,
         post_streamed/5, slow_download/4, slow_download/5, parallel_get/4, memory_total/0, hammer/4, hammer_stop/1,
         now_ms/0, table_version/1, host_known/1, ws_count/1, going_away_closes/0,
         gateway_up/0, gateway_down/1, t_replace_race/0, norm_host/1,
         pause_app/1, resume_app/1, start_blackhole/0, open_loop/7, open_loop_stop/1,
         metric_sum/1, breaker_state/1, breaker_report_fail/1, breaker_report_ok/1,
         allow_retry_n/1, note_requests/1, inflight_count/1, now_ms_/0, group_counts/1, metric2/2, t_replace/3, t_group/5, t_remove_group/4, t_hosts/4, t_drop/3,
         t_lookup/1, t_pick/4, t_pin/4, t_token/4, set_selector/1, reset_selector/0,
         metrics/0, metric/1, pool_idle/2, with_config/1, sleep_until/2,
         affinity_token/3, set_affinity_secret/1]).

%% =============================================================== certs

certificate(Name) ->
    #{cert := Der, key := Key} =
        public_key:pkix_test_root_cert(binary_to_list(Name), [{key, {namedCurve, secp256r1}}, {digest, sha256}]),
    Pem = public_key:pem_encode([{'Certificate', Der, not_encrypted}]),
    {Pem, public_key:der_encode('ECPrivateKey', Key), Der}.

fresh_store() ->
    stop_registered(edge_proxy_store),
    {ok, _} = gen_server:start({local, edge_proxy_store}, edge_proxy_store, [], []),
    nil.

put_cert(Domain, Chain, Key) ->
    case edge_proxy_store:put_cert(Domain, Chain, Key) of
        ok -> {ok, nil};
        {error, R} -> {error, R}
    end.

has_no_name() -> edge_proxy_store:has_cert(undefined).

sni_leaf(Name) ->
    case edge_proxy_store:sni(binary_to_list(Name)) of
        [] -> {error, nil};
        [{certs_keys, [#{cert := [Leaf | _]}]}] -> {ok, Leaf}
    end.

suspend_store() -> sys:suspend(edge_proxy_store), nil.
resume_store() -> sys:resume(edge_proxy_store), nil.

default_cn() -> <<"gooey edge default">>.

leaf_cn(Der) ->
    #'OTPCertificate'{tbsCertificate = Tbs} = public_key:pkix_decode_cert(Der, otp),
    {rdnSequence, Rdns} = Tbs#'OTPTBSCertificate'.subject,
    hd([value(V) || [{'AttributeTypeAndValue', {2,5,4,3}, V}] <- Rdns]).

value({utf8String, V}) -> V;
value({printableString, V}) -> list_to_binary(V);
value(V) when is_list(V) -> list_to_binary(V);
value(V) -> V.

%% ================================================================ edge

%% The whole edge on ephemeral ports (HTTP, HTTPS, metrics), no control
%% plane: tests play the gateway by pushing the same messages it would.
%% `Config`: overrides for `edge_proxy_config`.
start_edge(Pairs) ->
    %% The setting names are atoms the config module defines: load it first.
    _ = edge_proxy_config:defaults(),
    Config = maps:from_list([{binary_to_existing_atom(K), V} || {K, V} <- Pairs]),
    case persistent_term:get(edge_test_sup, undefined) of
        undefined -> ok;
        Previous -> stop_edge(Previous)
    end,
    [stop_registered(N) || N <- [edge_proxy_store, edge_proxy_control]],
    persistent_term:erase(edge_proxy_selector),
    {ok, _} = application:ensure_all_started(ssl),
    {ok, _} = application:ensure_all_started(cowboy),
    edge_proxy_config:set(maps:merge(#{drain_timeout_ms => 300000, drain_check_ms => 50,
                                       upstream_timeout_ms => 5000}, Config)),
    edge_proxy_affinity:set_secret(<<"edge-test-affinity-secret-0123456789">>),
    {ok, Sup} = edge_proxy_sup:start_link(#{https_port => 0, http_port => 0,
                                            control_plane_nodes => [], metrics_port => 0}),
    unlink(Sup),
    persistent_term:put(edge_test_sup, Sup),
    Sup.

stop_edge(Sup) ->
    persistent_term:erase(edge_test_sup),
    Ref = monitor(process, Sup),
    exit(Sup, shutdown),
    receive {'DOWN', Ref, _, _, _} -> nil after 10000 -> nil end.

edge_ports() ->
    {edge_proxy_https:port(), edge_proxy_listener:port(http), edge_proxy_listener:port(metrics)}.

with_config(Config) -> edge_proxy_config:set(Config), nil.

%% Delivers a message to the edge's control process as the gateway would,
%% and returns once it has been handled.
push(Msg) ->
    edge_proxy_control ! Msg,
    _ = sys:get_state(edge_proxy_control),
    nil.

%% A full routes snapshot: `Hosts` = [{Host, AppId, Port}], `Groups` =
%% [{AppId, Port, Seq, [Target]}], a target `{target, Id, Node, Host, Port,
%% State, Release}`.
install(Epoch, Hosts, Groups) ->
    push({gooey_edge_routes, Epoch, Hosts, Groups}).

install_group(Epoch, AppId, Port, Seq, Targets) ->
    push({gooey_edge_group, Epoch, AppId, Port, Seq, Targets}).

%% What the table holds for a route, as `{Id, State, Release}`.
table_targets(AppId, Port) ->
    case edge_proxy_table:group({AppId, Port}) of
        {ok, _, Ts} -> [{Id, State, Rel} || #{id := Id, state := State, release := Rel} <- Ts];
        {error, _} -> []
    end.

rr_reset() -> ets:delete_all_objects(edge_proxy_rr), nil.

%% ============================================================ fake apps

%% An app instance: an HTTP/1.1 server on an ephemeral port that answers
%% with who it is (`X-App-Id`, `X-Instance-Id`). Returns `{Host, Port,
%% Handle}`. Paths: / (id), /echo (body back), /big/N, /chunked, /close,
%% /slow/Ms, /status/N, /cookies, /hold (never answers), /ws (WebSocket
%% echo), anything else is `/`. Each request's head is sent to the process
%% that started it.
start_app(AppId, InstanceId) ->
    Tab = ets:new(app, [public, set]),
    ets:insert(Tab, [{connections, 0}, {requests, 0}, {mode, normal}]),
    {ok, L} = gen_tcp:listen(0, [binary, {active, false}, {reuseaddr, true}, {backlog, 512}]),
    {ok, Port} = inet:port(L),
    State = #{app => AppId, instance => InstanceId, owner => self(), tab => Tab},
    Pid = spawn(fun() -> accept_loop(L, State) end),
    ok = gen_tcp:controlling_process(L, Pid),
    ets:insert(Tab, [{port, Port}, {acceptor, Pid}, {state, State}]),
    {<<"127.0.0.1">>, Port, {Pid, Tab}}.

%% The instance goes away - its port stops answering and every open
%% connection breaks - but can come back on the same port (`resume_app/1`):
%% a node that was down and is up again.
pause_app({_, Tab} = App) ->
    exit(ets:lookup_element(Tab, acceptor, 2), kill),
    [exit(C, kill) || {{conn, C}} <- ets:tab2list(Tab)],
    ets:match_delete(Tab, {{conn, '_'}}),
    timer:sleep(50),
    _ = App,
    nil.

resume_app({_, Tab}) ->
    Port = ets:lookup_element(Tab, port, 2),
    State = ets:lookup_element(Tab, state, 2),
    {ok, L} = gen_tcp:listen(Port, [binary, {active, false}, {reuseaddr, true}, {backlog, 512}]),
    Pid = spawn(fun() -> accept_loop(L, State) end),
    ok = gen_tcp:controlling_process(L, Pid),
    ets:insert(Tab, {acceptor, Pid}),
    nil.

%% An address that accepts no connections and drops the rest: the listen queue
%% is full and nothing is ever accepted, so a new connect gets no answer - what
%% a stopped VM or a partitioned node looks like to a connect. `{Host, Port}`.
start_blackhole() ->
    {ok, L} = gen_tcp:listen(0, [binary, {active, false}, {backlog, 0}, {reuseaddr, true}]),
    {ok, Port} = inet:port(L),
    %% Fill the queue where the platform lets a connect through at all (on
    %% some, even the first connect is left hanging - which is the point).
    Fillers = lists:flatmap(fun(_) ->
        case gen_tcp:connect("127.0.0.1", Port, [binary, {active, false}], 300) of
            {ok, S} -> [S];
            {error, _} -> []
        end
    end, lists:seq(1, 2)),
    Holder = spawn(fun() -> _ = {L, Fillers}, timer:sleep(infinity) end),
    ok = gen_tcp:controlling_process(L, Holder),
    [gen_tcp:controlling_process(S, Holder) || S <- Fillers],
    {<<"127.0.0.1">>, Port}.

%% The instance dies: it stops accepting and every open connection to it
%% breaks.
stop_app({Pid, Tab}) ->
    exit(Pid, kill),
    [exit(C, kill) || {{conn, C}} <- ets:tab2list(Tab)],
    nil.

app_connections({_, Tab}) -> ets:lookup_element(Tab, connections, 2).
app_requests({_, Tab}) -> ets:lookup_element(Tab, requests, 2).

%% `Mode`: `normal`, or `down` (accept and close at once - an instance that
%% is up but not answering).
set_app_mode({_, Tab}, Mode) -> ets:insert(Tab, {mode, binary_to_atom(Mode)}), nil.

accept_loop(L, #{tab := Tab} = State) ->
    case gen_tcp:accept(L) of
        {ok, S} ->
            ets:update_counter(Tab, connections, 1),
            case ets:lookup_element(Tab, mode, 2) of
                down -> gen_tcp:close(S);
                _ ->
                    Conn = spawn(fun() -> receive go -> app_conn(S, State) end end),
                    ets:insert(Tab, {{conn, Conn}}),
                    ok = gen_tcp:controlling_process(S, Conn),
                    Conn ! go
            end,
            accept_loop(L, State);
        {error, _} -> ok
    end.

app_conn(S, #{tab := Tab} = State) ->
    inet:setopts(S, [{packet, http_bin}, {active, false}]),
    case gen_tcp:recv(S, 0, 60000) of
        {ok, {http_request, Method, {abs_path, Path}, Version}} ->
            Headers = app_headers(S, []),
            inet:setopts(S, [{packet, raw}]),
            ets:update_counter(Tab, requests, 1),
            Body = app_body(S, Headers),
            Head = iolist_to_binary([method_bin(Method), <<" ">>, Path, <<" HTTP/1.1\r\n">>,
                [[N, <<": ">>, V, <<"\r\n">>] || {N, V} <- Headers]]),
            maps:get(owner, State) ! {upstream_request, maps:get(instance, State), Head},
            case ets:lookup_element(Tab, mode, 2) of
                %% Reads the request and says nothing: a node that has stopped
                %% answering (a paused VM) with its connections still open.
                hang -> timer:sleep(infinity);
                %% Reads the request and hangs up: a node that died with the
                %% request in hand.
                reset -> gen_tcp:close(S);
                _ ->
                    case app_dispatch(S, State, method_bin(Method), Path, Version, Headers, Body) of
                        keep -> app_conn(S, State);
                        close -> gen_tcp:close(S)
                    end
            end;
        _ -> gen_tcp:close(S)
    end.

app_headers(S, Acc) ->
    case gen_tcp:recv(S, 0, 10000) of
        {ok, {http_header, _, Name, _, Value}} -> app_headers(S, [{hname(Name), Value} | Acc]);
        {ok, http_eoh} -> lists:reverse(Acc);
        _ -> lists:reverse(Acc)
    end.

hname(N) when is_atom(N) -> atom_to_binary(N);
hname(N) -> N.
method_bin(M) when is_atom(M) -> atom_to_binary(M);
method_bin(M) -> M.

app_header(Name, Headers) ->
    L = string:lowercase(Name),
    case [V || {N, V} <- Headers, string:lowercase(N) =:= L] of [V | _] -> V; [] -> undefined end.

app_body(S, Headers) ->
    case app_header(<<"content-length">>, Headers) of
        undefined ->
            case app_header(<<"transfer-encoding">>, Headers) of
                undefined -> <<>>;
                _ -> app_chunked(S, <<>>, <<>>)
            end;
        Len -> case binary_to_integer(Len) of 0 -> <<>>; N -> {ok, B} = gen_tcp:recv(S, N, 30000), B end
    end.

app_chunked(S, Buf, Acc) ->
    case binary:split(Buf, <<"\r\n">>) of
        [Line, Rest] ->
            Size = binary_to_integer(hd(binary:split(Line, <<";">>)), 16),
            case Size of
                0 -> %% trailing CRLF
                    _ = case Rest of <<"\r\n">> -> ok; _ -> gen_tcp:recv(S, 2 - byte_size(Rest), 5000) end,
                    Acc;
                _ ->
                    Need = Size + 2 - byte_size(Rest),
                    Full = case Need > 0 of
                        true -> {ok, M} = gen_tcp:recv(S, Need, 30000), <<Rest/binary, M/binary>>;
                        false -> Rest
                    end,
                    <<Data:Size/binary, "\r\n", Rest2/binary>> = Full,
                    app_chunked(S, Rest2, <<Acc/binary, Data/binary>>)
            end;
        [_] ->
            {ok, More} = gen_tcp:recv(S, 0, 30000),
            app_chunked(S, <<Buf/binary, More/binary>>, Acc)
    end.

app_dispatch(S, State, Method, Path, Version, Headers, Body) ->
    #{app := App, instance := Inst} = State,
    Id = [{<<"X-App-Id">>, App}, {<<"X-Instance-Id">>, Inst}],
    Close = Version =:= {1, 0} orelse
            (app_header(<<"connection">>, Headers) =/= undefined andalso
             string:lowercase(app_header(<<"connection">>, Headers)) =:= <<"close">>),
    {PathOnly, _} = case binary:split(Path, <<"?">>) of [P] -> {P, <<>>}; [P, Q] -> {P, Q} end,
    case binary:split(PathOnly, <<"/">>, [global]) of
        [<<>>, <<"ws">>] -> app_ws(S, State, Headers);
        [<<>>, <<"echo">>] ->
            app_reply(S, 200, Id, Body), keep_or(Close);
        [<<>>, <<"big">>, N] ->
            Size = binary_to_integer(N),
            gen_tcp:send(S, [<<"HTTP/1.1 200 OK\r\nContent-Length: ">>, N, <<"\r\n">>, headers(Id), <<"\r\n">>]),
            app_stream(S, Size),
            keep_or(Close);
        [<<>>, <<"chunked">>] ->
            gen_tcp:send(S, [<<"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n">>, headers(Id), <<"\r\n">>,
                             <<"1\r\na\r\n2\r\nbb\r\n3;ext=1\r\nccc\r\n0\r\nX-Trailer: t\r\n\r\n">>]),
            keep_or(Close);
        [<<>>, <<"close">>] ->
            gen_tcp:send(S, [<<"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: 2\r\n">>, headers(Id),
                             <<"\r\nok">>]),
            close;
        [<<>>, <<"slow">>, Ms] ->
            timer:sleep(binary_to_integer(Ms)),
            app_reply(S, 200, Id, <<App/binary, "/", Inst/binary>>), keep_or(Close);
        [<<>>, <<"status">>, N] ->
            app_reply(S, binary_to_integer(N), Id, <<"status">>), keep_or(Close);
        [<<>>, <<"cookies">>] ->
            gen_tcp:send(S, [<<"HTTP/1.1 200 OK\r\nSet-Cookie: a=1; Path=/\r\nSet-Cookie: b=2; HttpOnly\r\n">>,
                             <<"Content-Length: 2\r\n">>, headers(Id), <<"\r\nok">>]),
            keep_or(Close);
        [<<>>, <<"hold">>] ->
            timer:sleep(infinity);
        [<<>>, <<"drop">>] ->
            %% Answers keep-alive, then hangs up on the idle connection.
            app_reply(S, 200, Id, <<"dropping">>),
            timer:sleep(30),
            close;
        [<<>>, <<"head">>] when Method =:= <<"HEAD">> ->
            gen_tcp:send(S, [<<"HTTP/1.1 200 OK\r\nContent-Length: 1234\r\n">>, headers(Id), <<"\r\n">>]),
            keep_or(Close);
        _ ->
            app_reply(S, 200, Id, <<App/binary, "/", Inst/binary>>), keep_or(Close)
    end.

keep_or(true) -> close;
keep_or(false) -> keep.

headers(Pairs) -> [[N, <<": ">>, V, <<"\r\n">>] || {N, V} <- Pairs].

app_reply(S, Status, Id, Body) ->
    gen_tcp:send(S, [<<"HTTP/1.1 ">>, integer_to_binary(Status), <<" X\r\nContent-Length: ">>,
                     integer_to_binary(byte_size(Body)), <<"\r\n">>, headers(Id), <<"\r\n">>, Body]).

app_stream(_, 0) -> ok;
app_stream(S, N) ->
    Take = min(N, 65536),
    gen_tcp:send(S, binary:copy(<<"x">>, Take)),
    app_stream(S, N - Take).

%% --- the fake app's WebSocket: echoes text as `<instance>:<text>`

app_ws(S, State, Headers) ->
    Key = app_header(<<"sec-websocket-key">>, Headers),
    Accept = base64:encode(crypto:hash(sha, <<Key/binary, "258EAFA5-E914-47DA-95CA-C5AB0DC85B11">>)),
    #{app := App, instance := Inst} = State,
    gen_tcp:send(S, [<<"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n">>,
                     <<"Sec-WebSocket-Accept: ">>, Accept, <<"\r\nSet-Cookie: app=1\r\n">>,
                     headers([{<<"X-App-Id">>, App}, {<<"X-Instance-Id">>, Inst}]), <<"\r\n">>]),
    ws_loop(S, Inst, <<>>),
    close.

ws_loop(S, Inst, Buf) ->
    case ws_frame(Buf) of
        {ok, Op, Payload, Rest} ->
            case Op of
                1 when Payload =:= <<"big">> ->
                    Big = binary:copy(<<"B">>, 1048576),
                    Frame = <<1:1, 0:3, 1:4, 0:1, 127:7, (byte_size(Big)):64, Big/binary>>,
                    ws_slowly(S, Frame),
                    ws_loop(S, Inst, Rest);
                1 -> gen_tcp:send(S, ws_encode(1, <<Inst/binary, ":", Payload/binary>>)), ws_loop(S, Inst, Rest);
                8 -> gen_tcp:send(S, ws_encode(8, Payload)), gen_tcp:close(S);
                9 -> gen_tcp:send(S, ws_encode(10, Payload)), ws_loop(S, Inst, Rest);
                _ -> ws_loop(S, Inst, Rest)
            end;
        more ->
            case gen_tcp:recv(S, 0, 600000) of
                {ok, Data} -> ws_loop(S, Inst, <<Buf/binary, Data/binary>>);
                {error, _} -> gen_tcp:close(S)
            end
    end.

%% A frame sent in 64 KB pieces, pausing between them.
ws_slowly(_, <<>>) -> ok;
ws_slowly(S, Frame) ->
    Take = min(65536, byte_size(Frame)),
    <<Piece:Take/binary, Rest/binary>> = Frame,
    gen_tcp:send(S, Piece),
    timer:sleep(20),
    ws_slowly(S, Rest).

%% A client-to-server (masked) frame.
ws_frame(<<_Fin:1, _:3, Op:4, 1:1, Len:7, Rest/binary>>) when Len < 126 -> ws_masked(Op, Len, Rest);
ws_frame(<<_Fin:1, _:3, Op:4, 1:1, 126:7, Len:16, Rest/binary>>) -> ws_masked(Op, Len, Rest);
ws_frame(<<_Fin:1, _:3, Op:4, 1:1, 127:7, Len:64, Rest/binary>>) -> ws_masked(Op, Len, Rest);
ws_frame(_) -> more.

ws_masked(Op, Len, <<Mask:4/binary, Rest/binary>>) when byte_size(Rest) >= Len ->
    <<Payload:Len/binary, Tail/binary>> = Rest,
    {ok, Op, mask(Payload, Mask), Tail};
ws_masked(_, _, _) -> more.

mask(Payload, <<M1, M2, M3, M4>>) ->
    Key = [M1, M2, M3, M4],
    list_to_binary(lists:zipwith(fun(B, K) -> B bxor K end, binary_to_list(Payload),
                                 lists:sublist(lists:append(lists:duplicate(byte_size(Payload) div 4 + 1, Key)),
                                               byte_size(Payload)))).

ws_encode(Op, Payload) when byte_size(Payload) < 126 ->
    <<1:1, 0:3, Op:4, 0:1, (byte_size(Payload)):7, Payload/binary>>;
ws_encode(Op, Payload) ->
    <<1:1, 0:3, Op:4, 0:1, 126:7, (byte_size(Payload)):16, Payload/binary>>.

%% The head the app last saw for `Instance` (earlier ones discarded).
upstream_request(Instance) ->
    receive {upstream_request, Instance, Head} -> latest(Instance, Head)
    after 5000 -> {error, nil}
    end.

latest(Instance, Head) ->
    receive {upstream_request, Instance, Newer} -> latest(Instance, Newer)
    after 0 -> {ok, Head}
    end.

%% ============================================================== clients

%% A request through the edge with gun. `Opts`: `{protocol, http | http2}`,
%% `{headers, [{N, V}]}`, `{method, M}`, `{body, B}`. Returns
%% `{ok, Status, Headers, Body}` or `{error, Reason}`.
sni_some(Name) -> Name.
sni_none() -> none.

%% `Pairs`: `{<<"protocol">>, <<"http2">>}`, `{<<"header">>, <<"N", 0, "V">>}`,
%% `{<<"method">>, M}`, `{<<"body">>, B}`. Returns `{ok, {Status, Headers,
%% Body}}` or `{error, Reason}`.
get(Port, Sni, Host, Path, Pairs, Timeout) ->
    {ok, _} = application:ensure_all_started(gun),
    Protocol = case [P || {<<"protocol">>, P} <- Pairs] of
        [<<"http2">> | _] -> http2;
        _ -> http
    end,
    Method = case [M || {<<"method">>, M} <- Pairs] of [M0 | _] -> M0; [] -> <<"GET">> end,
    Headers = [{<<"host">>, Host} | [begin [N, V] = binary:split(NV, <<0>>), {N, V} end
                                      || {<<"header">>, NV} <- Pairs]],
    Body = case [B || {<<"body">>, B} <- Pairs] of [B0 | _] -> B0; [] -> <<>> end,
    case open_gun(Port, Sni, Protocol) of
        {ok, Conn} ->
            Ref = gun:request(Conn, Method, Path, Headers, Body),
            Result = collect(Conn, Ref, Timeout),
            gun:close(Conn),
            case Result of
                {ok, S, H, B} -> {ok, {S, H, B}};
                {error, _} = E -> E
            end;
        {error, _} = E -> E
    end.

open_gun(Port, Sni, Protocol) ->
    TlsOpts = [{verify, verify_none}, {server_name_indication, sni_opt(Sni)}],
    Opts = #{transport => tls, tls_opts => TlsOpts, protocols => [Protocol],
             retry => 0, http_opts => #{keepalive => infinity}},
    case gun:open("127.0.0.1", Port, Opts) of
        {ok, Conn} ->
            case gun:await_up(Conn, 5000) of
                {ok, _} -> {ok, Conn};
                {error, Reason} -> gun:close(Conn), {error, fmt(Reason)}
            end;
        {error, Reason} -> {error, fmt(Reason)}
    end.

sni_opt(none) -> disable;
sni_opt(Name) -> binary_to_list(Name).

collect(Conn, Ref, Timeout) ->
    case gun:await(Conn, Ref, Timeout) of
        {response, fin, Status, Headers} -> {ok, Status, Headers, <<>>};
        {response, nofin, Status, Headers} ->
            case gun:await_body(Conn, Ref, Timeout) of
                {ok, Body} -> {ok, Status, Headers, Body};
                {ok, Body, _Trailers} -> {ok, Status, Headers, Body};
                {error, Reason} -> {error, fmt(Reason)}
            end;
        {error, Reason} -> {error, fmt(Reason)}
    end.

%% A kept-open connection for several requests (and to see the certificate
%% and protocol it negotiated). `Protocol`: `<<"http">>` or `<<"http2">>`.
open_conn(Port, Sni, Protocol) ->
    {ok, _} = application:ensure_all_started(gun),
    P = case Protocol of <<"http2">> -> http2; _ -> http end,
    open_gun(Port, Sni, P).

conn_get(Conn, Host, Path) ->
    Ref = gun:get(Conn, Path, [{<<"host">>, Host}]),
    case collect(Conn, Ref, 10000) of
        {ok, S, H, B} -> {ok, {S, H, B}};
        {error, _} = E -> E
    end.

conn_close(Conn) -> gun:close(Conn), nil.

%% The leaf certificate the server presented on this connection.
conn_cert(Conn) ->
    #{socket := Socket} = gun:info(Conn),
    {ok, Der} = ssl:peercert(Socket),
    Der.

%% The ALPN protocol negotiated on this connection.
conn_alpn(Conn) ->
    #{socket := Socket} = gun:info(Conn),
    case ssl:negotiated_protocol(Socket) of
        {ok, P} -> P;
        _ -> <<>>
    end.

%% Whether a client offering only `Version` (`<<"tlsv1.1">>`, ...) gets a
%% handshake: `{ok, Negotiated}` or `{error, Reason}` - the client offers every
%% suite it has for that version, so a refusal is the server's.
tls_handshake(Port, Version) ->
    V = binary_to_atom(Version),
    case ssl:connect("127.0.0.1", Port, [binary, {active, false}, {verify, verify_none},
                                         {versions, [V]},
                                         {ciphers, ssl:cipher_suites(all, V)},
                                         {server_name_indication, "x.example"}], 5000) of
        {ok, S} ->
            {ok, [{protocol, Proto}]} = ssl:connection_information(S, [protocol]),
            ssl:close(S),
            {ok, atom_to_binary(Proto)};
        {error, Reason} -> {error, fmt(Reason)}
    end.

%% A pushed HTTP-01 answer, as the control plane's gateway would send.
put_challenge(Token, KeyAuth) ->
    push({gooey_edge_challenge, Token, KeyAuth}).

%% Raw bytes over TLS: what the edge answers, up to close.
raw(Port, Sni, Request) ->
    SniOpt = case Sni of none -> [{server_name_indication, disable}];
                         _ -> [{server_name_indication, binary_to_list(Sni)}] end,
    case ssl:connect("127.0.0.1", Port, [binary, {active, false}, {verify, verify_none},
                                          {alpn_advertised_protocols, [<<"http/1.1">>]} | SniOpt], 5000) of
        {ok, S} ->
            ok = ssl:send(S, Request),
            Raw = recv_all(S, <<>>),
            ssl:close(S),
            {ok, Raw};
        {error, R} -> {error, fmt(R)}
    end.

recv_all(S, Acc) ->
    case ssl:recv(S, 0, 3000) of
        {ok, Data} -> recv_all(S, <<Acc/binary, Data/binary>>);
        {error, _} -> Acc
    end.

%% Plain HTTP: `{Status, Location, Body}`.
http_get(Port, Host, Path) ->
    {ok, S} = gen_tcp:connect("127.0.0.1", Port, [binary, {active, false}], 5000),
    ok = gen_tcp:send(S, [<<"GET ">>, Path, <<" HTTP/1.1\r\nHost: ">>, Host, <<"\r\n\r\n">>]),
    Raw = tcp_all(S, <<>>),
    gen_tcp:close(S),
    case binary:split(Raw, <<"\r\n\r\n">>) of
        [Head, Body] ->
            [StatusLine | _] = binary:split(Head, <<"\r\n">>),
            [_, Code | _] = binary:split(StatusLine, <<" ">>, [global]),
            Location = case re:run(Head, <<"\r\nLocation: ([^\r]*)">>, [{capture, [1], binary}]) of
                {match, [L]} -> L; nomatch -> <<>> end,
            {binary_to_integer(Code), Location, Body};
        _ -> {0, <<>>, Raw}
    end.

tcp_all(S, Acc) ->
    case gen_tcp:recv(S, 0, 3000) of
        {ok, D} -> tcp_all(S, <<Acc/binary, D/binary>>);
        {error, _} -> Acc
    end.

%% --- WebSockets (gun). `ws_open` returns `{ok, {Conn, Headers}}` (the
%% handshake response's headers), or `{error, Reason}` - `<<"refused:Status">>`
%% when the answer was an ordinary response.

ws_open(Port, Sni, Host, Path, ExtraHeaders) ->
    {ok, _} = application:ensure_all_started(gun),
    case open_gun(Port, Sni, http) of
        {ok, Conn} ->
            Ref = gun:ws_upgrade(Conn, Path, [{<<"host">>, Host} | ExtraHeaders]),
            receive
                {gun_upgrade, Conn, Ref, [<<"websocket">>], Headers} -> {ok, {{Conn, Ref}, Headers}};
                {gun_response, Conn, Ref, _, Status, _Headers} ->
                    gun:close(Conn),
                    {error, <<"refused:", (integer_to_binary(Status))/binary>>};
                {gun_error, Conn, Ref, Reason} -> gun:close(Conn), {error, fmt(Reason)}
            after 5000 -> gun:close(Conn), {error, <<"timeout">>}
            end;
        {error, _} = E -> E
    end.

ws_send({Conn, Ref}, Text) -> gun:ws_send(Conn, Ref, {text, Text}), nil.

%% The next text frame, or  /  / .
ws_recv({Conn, _Ref}, Timeout) ->
    receive
        {gun_ws, Conn, _, {text, Text}} -> {text, Text};
        {gun_ws, Conn, _, {close, Code, _}} -> {close, Code};
        {gun_ws, Conn, _, close} -> {close, 1005};
        {gun_down, Conn, _, _, _} -> closed;
        {gun_error, Conn, _, _} -> closed
    after Timeout -> timeout
    end.

ws_close({Conn, _Ref}) -> gun:close(Conn), nil.

%% Whether the connection went down within `Timeout`.
ws_down({Conn, _Ref}, Timeout) ->
    receive
        {gun_down, Conn, _, _, _} -> true;
        {gun_ws, Conn, _, {close, _, _}} -> true
    after Timeout -> false
    end.

%% ============================================================== metrics

metrics() ->
    {ok, S} = gen_tcp:connect("127.0.0.1", edge_proxy_listener:port(metrics), [binary, {active, false}], 2000),
    ok = gen_tcp:send(S, <<"GET /metrics HTTP/1.1\r\nHost: x\r\n\r\n">>),
    Raw = tcp_all(S, <<>>),
    gen_tcp:close(S),
    [_, Body] = binary:split(Raw, <<"\r\n\r\n">>),
    Body.

metric(Key) -> edge_proxy_metrics:get(Key).

pool_idle(Host, Port) -> edge_proxy_pool:idle_count(Host, Port).

%% Polls until `Fun()` is true, up to `Ms`.
sleep_until(Fun, Ms) when Ms > 0 ->
    case Fun() of
        true -> true;
        false -> timer:sleep(25), sleep_until(Fun, Ms - 25)
    end;
sleep_until(_, _) -> false.

affinity_token(AppId, Port, TargetId) ->
    edge_proxy_affinity:token({AppId, Port}, TargetId, <<"edge-test-affinity-secret-0123456789">>).

set_affinity_secret(Secret) -> edge_proxy_affinity:set_secret(Secret), nil.

%% ================================================================= misc

fmt(Term) -> iolist_to_binary(io_lib:format("~p", [Term])).

stop_registered(Name) ->
    case whereis(Name) of
        undefined -> ok;
        Pid ->
            Ref = monitor(process, Pid),
            exit(Pid, kill),
            receive {'DOWN', Ref, _, _, _} -> ok after 5000 -> ok end
    end.

%% ======================================================== more clients

%% A request whose body is sent in pieces (so no length is known up front):
%% over HTTP/1.1 gun sends it chunked, over HTTP/2 as DATA frames. Returns
%% `{ok, {Status, Headers, Body}}`.
post_streamed(Port, Sni, Host, Path, {Protocol, Pieces}) ->
    {ok, _} = application:ensure_all_started(gun),
    P = case Protocol of <<"http2">> -> http2; _ -> http end,
    {ok, Conn} = open_gun(Port, Sni, P),
    Ref = gun:headers(Conn, <<"POST">>, Path, [{<<"host">>, Host}]),
    lists:foreach(fun(Piece) -> gun:data(Conn, Ref, nofin, Piece) end, Pieces),
    gun:data(Conn, Ref, fin, <<>>),
    Result = collect(Conn, Ref, 30000),
    gun:close(Conn),
    case Result of
        {ok, S, H, B} -> {ok, {S, H, B}};
        {error, _} = E -> E
    end.

%% Downloads `Path` through the edge with a client that stops reading for
%% `PauseMs` after the response starts, sampling the VM's memory while the
%% edge is pushed against a client that isn't keeping up. Returns
%% `{BytesReceived, BaselineMemory, PeakMemory}`.
slow_download(Port, Sni, Host, Path, PauseMs) ->
    {ok, S} = ssl:connect("127.0.0.1", Port,
                          [binary, {active, false}, {verify, verify_none},
                           {alpn_advertised_protocols, [<<"http/1.1">>]},
                           {server_name_indication, binary_to_list(Sni)}, {recbuf, 4096}], 5000),
    Baseline = memory_total(),
    ok = ssl:send(S, [<<"GET ">>, Path, <<" HTTP/1.1\r\nHost: ">>, Host, <<"\r\nConnection: close\r\n\r\n">>]),
    {ok, First} = ssl:recv(S, 0, 5000),
    Peak0 = sample_memory(PauseMs, memory_total()),
    {Received, Peak} = drain(S, byte_size(First), Peak0),
    ssl:close(S),
    {Received, Baseline, Peak}.

sample_memory(Ms, Peak) when Ms =< 0 -> Peak;
sample_memory(Ms, Peak) ->
    timer:sleep(25),
    sample_memory(Ms - 25, max(Peak, memory_total())).

drain(S, Total, Peak) ->
    case ssl:recv(S, 0, 10000) of
        {ok, Data} -> drain(S, Total + byte_size(Data), max(Peak, memory_total()));
        {error, _} -> {Total, Peak}
    end.

memory_total() -> erlang:memory(total).

slow_download(Port, Host, Path, PauseMs) -> slow_download(Port, Host, Host, Path, PauseMs).

%% `N` requests at once, each on its own connection; their statuses.
parallel_get(Port, Host, Path, N) ->
    Self = self(),
    Pids = [spawn_link(fun() ->
        R = case get(Port, Host, Host, Path, [], 20000) of
            {ok, {Status, _, _}} -> Status;
            {error, _} -> 0
        end,
        Self ! {done, self(), R}
    end) || _ <- lists:seq(1, N)],
    [receive {done, P, R} -> R after 30000 -> 0 end || P <- Pids].

%% --- a load generator: `Workers` processes, each on a connection of its own,
%% requesting from `Hosts` in turn until stopped; every request is recorded
%% as `{StartedAtMs, Status, Host, InstanceId}`.
hammer(Port, Hosts, Workers, Protocol) ->
    {ok, _} = application:ensure_all_started(gun),
    Parent = self(),
    P = case Protocol of <<"http2">> -> http2; _ -> http end,
    [spawn_link(fun() -> hammer_worker(Parent, Port, Hosts, P, N) end) || N <- lists:seq(1, Workers)].

%% One connection per host, opened as needed: a connection is for the host
%% it was opened for (its certificate covers that name).
hammer_worker(Parent, Port, Hosts, Protocol, N) ->
    hammer_loop(Parent, Port, Protocol, Hosts, N, #{}, []).

hammer_loop(Parent, Port, Protocol, Hosts, N, Conns, Acc) ->
    receive
        {stop, From} ->
            [gun:close(C) || C <- maps:values(Conns)],
            From ! {hammered, self(), lists:reverse(Acc)}
    after 0 ->
        Host = lists:nth((N + length(Acc)) rem length(Hosts) + 1, Hosts),
        {Conn, Conns1} = case maps:find(Host, Conns) of
            {ok, C} -> {C, Conns};
            error ->
                {ok, C} = open_gun(Port, Host, Protocol),
                {C, Conns#{Host => C}}
        end,
        Started = erlang:monotonic_time(millisecond),
        {Rec, Conns2} = case hammer_get(Conn, Host) of
            {ok, Status, Inst} -> {{Started, Status, Host, Inst}, Conns1};
            {error, Reason} ->
                case is_down(Reason) of
                    %% The server ended the connection (cowboy does, gracefully,
                    %% after `max_keepalive` requests): what any client does is
                    %% reconnect and ask again.
                    true ->
                        gun:close(Conn),
                        {ok, C2} = open_gun(Port, Host, Protocol),
                        case hammer_get(C2, Host) of
                            {ok, Status, Inst} -> {{Started, Status, Host, Inst}, Conns1#{Host => C2}};
                            {error, R2} -> {{Started, 0, Host, R2}, Conns1#{Host => C2}}
                        end;
                    false -> {{Started, 0, Host, Reason}, Conns1}
                end
        end,
        hammer_loop(Parent, Port, Protocol, Hosts, N, Conns2, [Rec | Acc])
    end.

hammer_get(Conn, Host) ->
    Ref = gun:get(Conn, <<"/">>, [{<<"host">>, Host}]),
    case collect(Conn, Ref, 15000) of
        {ok, Status, Headers, _} ->
            Inst = case lists:keyfind(<<"x-instance-id">>, 1, Headers) of {_, I} -> I; false -> <<>> end,
            {ok, Status, Inst};
        {error, Reason} -> {error, Reason}
    end.

is_down(Reason) when is_binary(Reason) ->
    binary:match(Reason, [<<"down">>, <<"noproc">>]) =/= nomatch;
is_down(_) -> false.

%% Stops the workers; returns every request they made, oldest first.
hammer_stop(Pids) ->
    [P ! {stop, self()} || P <- Pids],
    lists:sort(lists:append([receive {hammered, P, R} -> R after 30000 -> [] end || P <- Pids])).

%% ====================================================== table inspection

table_version(Key) ->
    case edge_proxy_table:group(Key) of
        {ok, {_, Seq}, _} -> Seq;
        {error, _} -> -1
    end.

host_known(Host) -> edge_proxy_table:lookup(Host) =/= {error, unknown_host}.

%% Open upgraded connections on a target.
ws_count(TargetId) -> edge_proxy_conns:count(TargetId).

going_away_closes() -> edge_proxy_metrics:get({ws_closed, going_away}).

%% ================================================= table unit-test helpers

norm_host(Host) ->
    case edge_proxy_table:normalize_host(Host) of
        {ok, H} -> {ok, H};
        error -> {error, nil}
    end.

%% Transitions as short strings: "added:ID", "state:ready>draining:ID",
%% "updated:ID", "removed:ID".
describe(Transitions) ->
    [describe_one(T) || T <- Transitions].

describe_one({_Key, {added, #{id := Id}}}) -> <<"added:", Id/binary>>;
describe_one({_Key, {updated, #{id := Id}}}) -> <<"updated:", Id/binary>>;
describe_one({_Key, {removed, #{id := Id}}}) -> <<"removed:", Id/binary>>;
describe_one({_Key, {state, From, #{id := Id, state := To}}}) ->
    <<"state:", (atom_to_binary(From))/binary, ">", (atom_to_binary(To))/binary, ":", Id/binary>>.

t_replace(Epoch, Hosts, Groups) -> describe(edge_proxy_table:replace(Epoch, Hosts, Groups)).

%% `{Outcome, Transitions}`, Outcome `<<"applied">>` or `<<"stale">>`.
t_group(Epoch, App, Port, Seq, Targets) ->
    {Outcome, Ts} = edge_proxy_table:apply_group(Epoch, App, Port, Seq, Targets),
    {atom_to_binary(Outcome), describe(Ts)}.

t_remove_group(Epoch, App, Port, Seq) ->
    {Outcome, Ts} = edge_proxy_table:remove_group(Epoch, App, Port, Seq),
    {atom_to_binary(Outcome), describe(Ts)}.

t_hosts(Epoch, Seq, Added, Removed) ->
    atom_to_binary(edge_proxy_table:apply_hosts(Epoch, Seq, Added, Removed)).

t_drop(App, Port, Id) -> describe(edge_proxy_table:drop_target({App, Port}, Id)).

%% `{ok, {App, Port, [{Id, State}]}}` or `{error, nil}`.
t_lookup(Host) ->
    case edge_proxy_table:lookup(Host) of
        {ok, {App, Port}, Ts} -> {ok, {App, Port, [{Id, atom_to_binary(S)} || #{id := Id, state := S} <- Ts]}};
        {error, _} -> {error, nil}
    end.

wire_to_map({target, Id, Node, Host, Port, State, Release}) ->
    #{id => Id, node => Node, host => Host, port => Port, state => State, release => Release}.

%% The id picked by the selection policy, or `{error, <<"no_ready">>}`.
t_pick(App, Port, Targets, Pin) ->
    Ctx = case Pin of {some, PinId} -> #{pin => PinId}; none -> #{} end,
    case edge_proxy_select:pick({App, Port}, [wire_to_map(T) || T <- Targets], Ctx) of
        {ok, #{id := Id}} -> {ok, Id};
        {error, R} -> {error, atom_to_binary(R)}
    end.

%% The target a request's cookies pin it to: `{some, Id}` / `none`.
t_pin(Cookies, App, Port, Targets) ->
    %% As the router calls it: with the route's ready targets.
    Ready = edge_proxy_select:ready([wire_to_map(T) || T <- Targets]),
    case edge_proxy_affinity:pin(Cookies, {App, Port}, Ready) of
        undefined -> none;
        Id -> {some, Id}
    end.

t_token(App, Port, Id, Secret) -> edge_proxy_affinity:token({App, Port}, Id, Secret).

set_selector(Module) -> persistent_term:put(edge_proxy_selector, binary_to_atom(Module)), nil.
reset_selector() -> persistent_term:erase(edge_proxy_selector), nil.

now_ms() -> erlang:monotonic_time(millisecond).

%% A stand-in for the control plane's gateway process: the edge subscribes to
%% it by being sent its snapshot, and watches it (so killing it is the edge
%% losing the control plane).
gateway_up() ->
    Gateway = spawn(fun() -> receive stop -> ok end end),
    edge_proxy_control ! {gooey_edge_snapshot, Gateway, [], []},
    _ = sys:get_state(edge_proxy_control),
    Gateway.

gateway_down(Gateway) ->
    Ref = monitor(process, Gateway),
    exit(Gateway, kill),
    receive {'DOWN', Ref, _, _, _} -> ok after 2000 -> ok end,
    _ = sys:get_state(edge_proxy_control),
    nil.

%% Readers look hosts up continuously while the whole table is replaced over and
%% over with the same content. Returns how many lookups saw anything missing
%% (an unknown host, or a route with no targets): none, if a full snapshot
%% is applied without a gap.
t_replace_race() ->
    Target = fun(Id) -> {target, Id, <<"n">>, <<"127.0.0.1">>, 8080, ready, 1} end,
    Hosts = [{<<"shop.example.com">>, <<"shop">>, 8080}, {<<"blog.example.com">>, <<"blog">>, 8080}],
    Groups = [{<<"shop">>, 8080, 1, [Target(<<"s1">>)]}, {<<"blog">>, 8080, 1, [Target(<<"b1">>)]}],
    edge_proxy_table:replace(1, Hosts, Groups),
    Self = self(),
    Readers = [spawn_link(fun() -> race_reader(Self, 0) end) || _ <- lists:seq(1, 4)],
    [edge_proxy_table:replace(1, Hosts, Groups) || _ <- lists:seq(1, 5000)],
    [R ! stop || R <- Readers],
    lists:sum([receive {misses, R, N} -> N after 5000 -> 1 end || R <- Readers]).

race_reader(Parent, Misses) ->
    receive stop -> Parent ! {misses, self(), Misses}
    after 0 ->
        Missing = lists:foldl(fun(Host, Acc) ->
            case edge_proxy_table:lookup(Host) of
                {ok, _, [_ | _]} -> Acc;
                _ -> Acc + 1
            end
        end, 0, [<<"shop.example.com">>, <<"blog.example.com">>]),
        race_reader(Parent, Misses + Missing)
    end.

%% ================================================== the failover test rig

%% Requests at a steady `Rps` - an open loop: `Workers` processes, each holding
%% a connection per host and sending on a timetable (not "as soon as the last
%% answer came"), so a node that stalls doesn't also slow the load. One request
%% in `PostEvery` is a POST (not idempotent, with a small body); the rest GET.
%% Every request is recorded as
%% `{StartedMs, Method, Status, Instance, DurationMs}`; a request that got no
%% answer at all has status 0.
open_loop(Port, Hosts, Workers, Rps, PostEvery, Protocol, Path) ->
    {ok, _} = application:ensure_all_started(gun),
    P = case Protocol of <<"http2">> -> http2; _ -> http end,
    Period = max(1, round(Workers * 1000 / Rps)),
    T0 = erlang:monotonic_time(millisecond),
    [spawn_link(fun() -> loop_worker(Port, Hosts, P, N, Period, T0 + N * (Period div Workers), PostEvery, Path, 0, #{}, []) end)
     || N <- lists:seq(0, Workers - 1)].

loop_worker(Port, Hosts, Protocol, N, Period, Next, PostEvery, Path, K, Conns, Acc) ->
    receive
        {stop, From} ->
            [gun:close(C) || C <- maps:values(Conns)],
            From ! {looped, self(), lists:reverse(Acc)}
    after 0 ->
        Now = erlang:monotonic_time(millisecond),
        case Next - Now of
            Wait when Wait > 0 -> timer:sleep(min(Wait, 20)),
                loop_worker(Port, Hosts, Protocol, N, Period, Next, PostEvery, Path, K, Conns, Acc);
            _ ->
                Host = lists:nth((N + K) rem length(Hosts) + 1, Hosts),
                {Conn, Conns1} = case maps:find(Host, Conns) of
                    {ok, C} -> {C, Conns};
                    error -> {ok, C} = open_gun(Port, Host, Protocol), {C, Conns#{Host => C}}
                end,
                Post = (K + N) rem PostEvery =:= 0,
                Started = erlang:monotonic_time(millisecond),
                {Rec, Conns2} = loop_request(Conn, Port, Host, Protocol, Post, Path, Started, Conns1),
                loop_worker(Port, Hosts, Protocol, N, Period, Next + Period, PostEvery, Path, K + 1, Conns2, [Rec | Acc])
        end
    end.

loop_request(Conn, Port, Host, Protocol, Post, Path, Started, Conns) ->
    case do_request(Conn, Host, Post, Path) of
        {ok, Status, Inst} -> {rec(Started, Post, Status, Inst), Conns};
        {error, Reason} ->
            case is_down(Reason) of
                true ->
                    %% The edge closed the connection (a graceful keep-alive
                    %% limit, say): reconnect and ask again, as a client would.
                    gen_tcp_safe_close(Conn),
                    {ok, C2} = open_gun(Port, Host, Protocol),
                    case do_request(C2, Host, Post, Path) of
                        {ok, Status, Inst} -> {rec(Started, Post, Status, Inst), Conns#{Host => C2}};
                        {error, R2} -> {rec(Started, Post, 0, R2), Conns#{Host => C2}}
                    end;
                false -> {rec(Started, Post, 0, Reason), Conns}
            end
    end.

gen_tcp_safe_close(Conn) -> try gun:close(Conn) catch _:_ -> ok end, ok.

rec(Started, Post, Status, Inst) ->
    {Started, case Post of true -> <<"POST">>; false -> <<"GET">> end, Status, Inst,
     erlang:monotonic_time(millisecond) - Started}.

do_request(Conn, Host, Post, Path) ->
    Ref = case Post of
        true -> gun:request(Conn, <<"POST">>, Path, [{<<"host">>, Host}], <<"payload">>);
        false -> gun:get(Conn, Path, [{<<"host">>, Host}])
    end,
    case collect(Conn, Ref, 20000) of
        {ok, Status, Headers, _} ->
            Inst = case lists:keyfind(<<"x-instance-id">>, 1, Headers) of {_, I} -> I; false -> <<>> end,
            {ok, Status, Inst};
        {error, Reason} -> {error, Reason}
    end.

open_loop_stop(Pids) ->
    [P ! {stop, self()} || P <- Pids],
    lists:sort(lists:append([receive {looped, P, R} -> R after 60000 -> [] end || P <- Pids])).

now_ms_() -> erlang:monotonic_time(millisecond).

%% ------------------------------------------------ what the edge recorded

%% Sum of every counter whose key is `{Tag, ...}` or `Tag`.
metric_sum(Tag) when is_binary(Tag) ->
    A = binary_to_atom(Tag),
    ets:foldl(fun({{K, _}, V}, Acc) when K =:= A -> Acc + V;
                 ({{K, _, _}, V}, Acc) when K =:= A -> Acc + V;
                 ({K, V}, Acc) when K =:= A -> Acc + V;
                 ({{K}, V}, Acc) when K =:= A -> Acc + V;
                 (_, Acc) -> Acc end, 0, edge_proxy_metrics).

breaker_state(Id) ->
    case edge_proxy_health:state(Id) of
        open -> <<"open">>;
        closed -> <<"closed">>;
        {failing, N} -> <<"failing:", (integer_to_binary(N))/binary>>
    end.

%% Straight at the breaker, as the request path would (`Target`: the wire tuple).
breaker_report_fail({target, Id, Node, Host, Port, _, _}) ->
    edge_proxy_health:report_fail(#{id => Id, host => Host, port => Port, node => Node}),
    sync_health().
breaker_report_ok(Id) -> edge_proxy_health:report_ok(Id), sync_health().
sync_health() -> _ = sys:get_state(edge_proxy_health), nil.

%% Asks the retry budget for `N` retries in a row: how many were granted.
allow_retry_n(N) -> length([x || _ <- lists:seq(1, N), edge_proxy_health:allow_retry()]).
note_requests(N) -> [edge_proxy_health:note_request() || _ <- lists:seq(1, N)], nil.

inflight_count(Id) -> length(ets:lookup(edge_proxy_inflight, Id)).

%% `Groups`: a map of key -> list; `[{Key, Length}]`, by key.
group_counts(Groups) ->
    lists:sort([{K, length(V)} || {K, V} <- maps:to_list(Groups)]).

metric2(Tag, Sub) -> edge_proxy_metrics:get({binary_to_atom(Tag), binary_to_atom(Sub)}).
