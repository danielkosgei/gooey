%% The ranch protocol for the HTTPS listener: `cowboy_tls` with one
%% addition. After the handshake it looks up which server name (SNI) the
%% client asked for and puts it in the connection's `env`, where
%% `edge_proxy_router` finds it - cowboy itself never exposes the TLS
%% socket to request handling, and the router needs the name to refuse a
%% request whose Host isn't covered by the certificate it arrived on.
%%
%% Mirrors cowboy 2.13's `cowboy_tls:connection_process/4` (which is why
%% cowboy is pinned exactly); everything else - ALPN to pick HTTP/2 or
%% HTTP/1.1, the connection loop - is cowboy's.
-module(edge_proxy_tls).
-behavior(ranch_protocol).

-export([start_link/3, connection_process/4]).

start_link(Ref, Transport, Opts) ->
    Pid = proc_lib:spawn_link(?MODULE, connection_process, [self(), Ref, Transport, Opts]),
    {ok, Pid}.

connection_process(Parent, Ref, Transport, Opts0) ->
    {ok, Socket} = ranch:handshake(Ref),
    Opts = with_sni(Socket, Opts0),
    Protocol = case ssl:negotiated_protocol(Socket) of
        {ok, <<"h2">>} -> cowboy_http2;
        _ -> cowboy_http
    end,
    _ = case maps:get(connection_type, Opts, supervisor) of
        worker -> ok;
        supervisor -> process_flag(trap_exit, true)
    end,
    Protocol:init(Parent, Ref, Socket, Transport, undefined, Opts).

with_sni(Socket, Opts) ->
    Sni = case ssl:connection_information(Socket, [sni_hostname]) of
        {ok, [{sni_hostname, Name}]} ->
            string:lowercase(string:trim(unicode:characters_to_binary(Name), trailing, "."));
        _ -> undefined
    end,
    Env = maps:get(env, Opts, #{}),
    Opts#{env => Env#{sni => Sni}}.
