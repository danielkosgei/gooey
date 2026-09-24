%% Minimal RFC 6455 framing - just enough for the connection-draining
%% test harness: single-frame text/close/ping/pong messages with payloads
%% under 64KiB. Shared, unchanged, by every version of the fixture app
%% (and by the load client, which is why decode/1 handles both masked
%% client frames and unmasked server frames).
-module(ws_frame).
-export([accept_key/1, encode/2, encode_masked/2, decode/1]).

-define(GUID, "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").

accept_key(Key) when is_binary(Key) ->
    base64:encode(crypto:hash(sha, <<Key/binary, ?GUID>>)).

%% Server -> client (unmasked). Opcode: text | close | ping | pong.
encode(Op, Payload) ->
    frame(opcode(Op), Payload, false).

%% Client -> server (masked, as RFC 6455 requires).
encode_masked(Op, Payload) ->
    frame(opcode(Op), Payload, true).

opcode(text) -> 1;
opcode(close) -> 8;
opcode(ping) -> 9;
opcode(pong) -> 10.

frame(Op, Payload, Masked) ->
    Len = byte_size(Payload),
    {LenBits, Ext} =
        if
            Len < 126 -> {Len, <<>>};
            true -> {126, <<Len:16>>}
        end,
    MaskBit = case Masked of true -> 1; false -> 0 end,
    Header = <<1:1, 0:3, Op:4, MaskBit:1, LenBits:7, Ext/binary>>,
    case Masked of
        true ->
            Key = crypto:strong_rand_bytes(4),
            <<Header/binary, Key/binary, (mask(Payload, Key))/binary>>;
        false ->
            <<Header/binary, Payload/binary>>
    end.

%% -> {ok, Op, Payload, Rest} | more
decode(<<_Fin:1, _:3, Op:4, Mask:1, Len7:7, Rest/binary>>) ->
    case ext_len(Len7, Rest) of
        more -> more;
        {Len, Rest1} ->
            case Mask of
                1 ->
                    case Rest1 of
                        <<Key:4/binary, Body:Len/binary, Tail/binary>> ->
                            {ok, opname(Op), mask(Body, Key), Tail};
                        _ -> more
                    end;
                0 ->
                    case Rest1 of
                        <<Body:Len/binary, Tail/binary>> -> {ok, opname(Op), Body, Tail};
                        _ -> more
                    end
            end
    end;
decode(_) -> more.

ext_len(126, <<L:16, Rest/binary>>) -> {L, Rest};
ext_len(126, _) -> more;
ext_len(127, <<L:64, Rest/binary>>) -> {L, Rest};
ext_len(127, _) -> more;
ext_len(L, Rest) -> {L, Rest}.

opname(1) -> text;
opname(8) -> close;
opname(9) -> ping;
opname(10) -> pong;
opname(Other) -> {other, Other}.

mask(Bin, Key) ->
    <<K0, K1, K2, K3>> = Key,
    mask(Bin, {K0, K1, K2, K3}, 0, <<>>).

mask(<<>>, _K, _I, Acc) -> Acc;
mask(<<B, Rest/binary>>, K, I, Acc) ->
    M = element((I rem 4) + 1, K),
    mask(Rest, K, I + 1, <<Acc/binary, (B bxor M)>>).
