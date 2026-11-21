# Changelog

## 0.1.0 (not released)

- Connect over WebSocket with JSON messages.
- `signin` (root, database, and record users), `authenticate` (a JWT), and `select_database`.
- `query` and `query_one`, with variables. A failed statement gives `StatementError` with its index. In a failed transaction, the error names the statement that caused it.
- `live` and `kill`. Changes go to a Gleam `Subject` as `Change` values.
- Reconnect with backoff (100 ms to 5 s). The connection signs in again, selects the database again, and starts each live query again with the same id. The subscriber gets `Resumed`. While the WebSocket is closed, calls fail at once with `Closed`.
- Decoders for record ids and datetimes.
