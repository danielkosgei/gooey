%% How observe/watch hands a frame to a subscriber: a plain message, so the
%% WebSocket connection process (control_plane_observe_http) can match it.
-module(control_plane_observe_watch_ffi).
-export([deliver/2]).

deliver(Pid, Frame) ->
    Pid ! {observe_watch_frame, Frame},
    nil.
