-module(blessing_surreal_ws_ffi).
-export([connect/4, send/3, recv/3, set_active_once/2, close/2]).

connect(http, Host, Port, Timeout) ->
    Opts = [binary, {active, false}, {packet, raw}],
    case gen_tcp:connect(binary_to_list(Host), Port, Opts, Timeout) of
        {ok, Socket} -> {ok, Socket};
        {error, Reason} -> {error, format_reason(Reason)}
    end;
connect(https, Host, Port, Timeout) ->
    _ = application:ensure_all_started(ssl),
    Opts = [
        binary,
        {active, false},
        {packet, raw},
        {verify, verify_peer},
        {cacerts, public_key:cacerts_get()},
        {customize_hostname_check, [
            {match_fun, public_key:pkix_verify_hostname_match_fun(https)}
        ]}
    ],
    case ssl:connect(binary_to_list(Host), Port, Opts, Timeout) of
        {ok, Socket} -> {ok, Socket};
        {error, Reason} -> {error, format_reason(Reason)}
    end.

send(http, Socket, Data) ->
    case gen_tcp:send(Socket, Data) of
        ok -> {ok, nil};
        {error, Reason} -> {error, format_reason(Reason)}
    end;
send(https, Socket, Data) ->
    case ssl:send(Socket, Data) of
        ok -> {ok, nil};
        {error, Reason} -> {error, format_reason(Reason)}
    end.

recv(http, Socket, Timeout) ->
    case gen_tcp:recv(Socket, 0, Timeout) of
        {ok, Data} -> {ok, Data};
        {error, Reason} -> {error, format_reason(Reason)}
    end;
recv(https, Socket, Timeout) ->
    case ssl:recv(Socket, 0, Timeout) of
        {ok, Data} -> {ok, Data};
        {error, Reason} -> {error, format_reason(Reason)}
    end.

set_active_once(http, Socket) ->
    case inet:setopts(Socket, [{active, once}]) of
        ok -> {ok, nil};
        {error, Reason} -> {error, format_reason(Reason)}
    end;
set_active_once(https, Socket) ->
    case ssl:setopts(Socket, [{active, once}]) of
        ok -> {ok, nil};
        {error, Reason} -> {error, format_reason(Reason)}
    end.

close(http, Socket) ->
    _ = gen_tcp:close(Socket),
    nil;
close(https, Socket) ->
    _ = ssl:close(Socket),
    nil.

format_reason(Reason) ->
    iolist_to_binary(io_lib:format("~p", [Reason])).
