-module(blessing_surreal_test_ffi).
-export([restart_surrealdb/0, stop_surrealdb/0, start_surrealdb/0, split_server/1]).
%% Control the test database with Docker Compose. The tests run in the project root.

restart_surrealdb() -> compose("restart -t 1 surrealdb"), wait_healthy().
stop_surrealdb() -> compose("stop -t 1 surrealdb"), nil.
start_surrealdb() -> compose("start surrealdb"), wait_healthy().

compose(Args) -> os:cmd("docker compose " ++ Args ++ " 2>&1").

wait_healthy() -> wait_healthy(50).
wait_healthy(0) -> erlang:error(surrealdb_not_healthy);
wait_healthy(N) ->
    case os:cmd("curl -s -o /dev/null -w '%{http_code}' localhost:8200/health") of
        "200" -> nil;
        _ -> timer:sleep(200), wait_healthy(N - 1)
    end.

%% A fake SurrealDB for one test: it answers each request with a result of
%% Size bytes, sent as a 64 KB first frame (FIN unset) and a continuation frame,
%% with a pause between them. So the two parts come in two socket reads.
%% Returns the port.
split_server(Size) ->
    {ok, Listen} = gen_tcp:listen(0, [binary, {active, false}, {reuseaddr, true}]),
    {ok, Port} = inet:port(Listen),
    spawn(fun() ->
        {ok, Socket} = gen_tcp:accept(Listen),
        {ok, Request} = read_headers(Socket, <<>>),
        Lower = string:lowercase(Request),
        {Start, _} = binary:match(Lower, <<"sec-websocket-key: ">>),
        Rest = binary:part(Request, Start + 19, byte_size(Request) - Start - 19),
        [Key | _] = binary:split(Rest, <<"\r\n">>),
        Accept = base64:encode(crypto:hash(sha, <<Key/binary, "258EAFA5-E914-47DA-95CA-C5AB0DC85B11">>)),
        ok = gen_tcp:send(Socket, <<"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n",
                                    "Connection: Upgrade\r\nSec-WebSocket-Accept: ", Accept/binary, "\r\n\r\n">>),
        answer_loop(Socket, Size)
    end),
    Port.

read_headers(Socket, Acc) ->
    case binary:match(Acc, <<"\r\n\r\n">>) of
        nomatch -> {ok, More} = gen_tcp:recv(Socket, 0, 5000), read_headers(Socket, <<Acc/binary, More/binary>>);
        _ -> {ok, Acc}
    end.

answer_loop(Socket, Size) ->
    case read_frame(Socket) of
        {ok, Payload} ->
            {match, [Id]} = re:run(Payload, <<"\"id\":\\s*(\"?[^,}\"]*\"?)">>, [{capture, all_but_first, binary}]),
            Text = binary:copy(<<"x">>, Size),
            Message = <<"{\"id\":", Id/binary, ",\"result\":[{\"status\":\"OK\",\"time\":\"0s\",\"result\":\"", Text/binary, "\"}]}">>,
            <<First:65536/binary, Last/binary>> = Message,
            Frame1 = <<0:1, 0:3, 1:4, 127, 65536:64, First/binary>>,
            Frame2 = <<1:1, 0:3, 0:4, (header_length(byte_size(Last)))/binary, Last/binary>>,
            %% like a real network: the end of the first frame and the start of
            %% the second come in one read, the rest of the second in a later one
            Bytes = <<Frame1/binary, Frame2/binary>>,
            Cut1 = 40000,
            Cut2 = byte_size(Frame1) + 1000,
            send_slow(Socket, [binary:part(Bytes, 0, Cut1),
                               binary:part(Bytes, Cut1, Cut2 - Cut1),
                               binary:part(Bytes, Cut2, byte_size(Bytes) - Cut2)]),
            answer_loop(Socket, Size);
        closed -> ok
    end.

send_slow(_, []) -> ok;
send_slow(Socket, [Part | Rest]) ->
    ok = gen_tcp:send(Socket, Part),
    timer:sleep(100),
    send_slow(Socket, Rest).

header_length(N) when N < 126 -> <<N>>;
header_length(N) when N < 65536 -> <<126, N:16>>;
header_length(N) -> <<127, N:64>>.

%% A client frame: masked. Only text frames come in this test.
read_frame(Socket) ->
    case gen_tcp:recv(Socket, 2, 5000) of
        {ok, <<_:4, _Opcode:4, 1:1, Len:7>>} ->
            Length = case Len of
                126 -> {ok, <<N:16>>} = gen_tcp:recv(Socket, 2), N;
                127 -> {ok, <<N:64>>} = gen_tcp:recv(Socket, 8), N;
                N -> N
            end,
            {ok, Mask} = gen_tcp:recv(Socket, 4),
            {ok, Masked} = gen_tcp:recv(Socket, Length),
            {ok, unmask(Masked, Mask, 0, <<>>)};
        _ -> closed
    end.

unmask(<<>>, _, _, Acc) -> Acc;
unmask(<<B, Rest/binary>>, Mask, I, Acc) ->
    M = binary:at(Mask, I rem 4),
    unmask(Rest, Mask, I + 1, <<Acc/binary, (B bxor M)>>).
