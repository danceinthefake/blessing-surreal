-module(blessing_surreal_test_ffi).
-export([restart_surrealdb/0, stop_surrealdb/0, start_surrealdb/0]).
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
