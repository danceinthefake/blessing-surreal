//// A SurrealDB client for Gleam. It talks to the SurrealDB RPC protocol over
//// WebSocket, with JSON messages.
////
//// This package is not from SurrealDB Ltd, and they do not support it.
////
//// ```gleam
//// let assert Ok(db) = surreal.connect("ws://localhost:8000/rpc", 5000)
//// let assert Ok(_) = surreal.signin(db, surreal.Root("root", "root"))
//// let assert Ok(_) = surreal.select_database(db, "main", "main")
//// let assert Ok(names) =
////   surreal.query_one(db, "SELECT VALUE name FROM user", [], decode.list(decode.string))
//// ```
////
//// If the WebSocket closes, the connection opens it again. It then signs in
//// again, selects the database again, and starts each live query again.

import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/process.{type Pid, type Subject}
import gleam/http/request.{type Request}
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/result
import gleam/string
import gleam/time/timestamp.{type Timestamp}
import stratus

/// A connection to SurrealDB. It stays valid when the WebSocket closes and
/// opens again.
pub opaque type Connection {
  Connection(subject: Subject(Message), timeout: Int)
}

pub type Error {
  /// The URL is wrong, or the first WebSocket handshake failed.
  ConnectFailed(reason: String)
  /// No answer came within the timeout of the connection.
  Timeout
  /// The WebSocket is closed now. The connection tries to open it again,
  /// so a later call can work.
  Closed
  /// SurrealDB refused the call, for example wrong credentials.
  RpcError(code: Int, message: String)
  /// One statement of a query failed. `index` starts at 0.
  StatementError(index: Int, message: String)
  /// The answer did not have the expected shape.
  UnexpectedResponse(errors: List(decode.DecodeError))
}

pub type Credentials {
  /// A root user, as `surreal start --user --pass` makes.
  Root(user: String, pass: String)
  /// A system user of one database, as `DEFINE USER ... ON DATABASE` makes.
  /// Its role (VIEWER, EDITOR, or OWNER) limits what it can do.
  Database(namespace: String, database: String, user: String, pass: String)
  /// A record user, through a `DEFINE ACCESS ... TYPE RECORD` with SIGNIN.
  Record(
    namespace: String,
    database: String,
    access: String,
    variables: List(#(String, Json)),
  )
}

/// A record id, for example `user:hafidz`.
pub type RecordId {
  RecordId(table: String, key: String)
}

pub type Action {
  Create
  Update
  Delete
  /// An action that this version of the package does not know.
  OtherAction(String)
}

/// A message from a live query. `live_id` is the id that `live` returned.
/// It stays the same after a reconnect.
pub type Notification {
  /// A row changed.
  Change(live_id: String, action: Action, record: RecordId, result: Dynamic)
  /// The WebSocket opened again, and the live query runs again. Changes
  /// while the WebSocket was closed are lost, so read the data again.
  Resumed(live_id: String)
}

/// Open a connection, for example to `ws://localhost:8000/rpc`.
/// The timeout in milliseconds is for each handshake and each call.
/// If the first handshake fails, this returns `ConnectFailed`.
pub fn connect(url: String, timeout: Int) -> Result(Connection, Error) {
  // gleam_http knows http and https only. The WebSocket upgrade is the same.
  let http_url = case url {
    "ws://" <> rest -> "http://" <> rest
    "wss://" <> rest -> "https://" <> rest
    _ -> url
  }
  use req <- result.try(
    request.to(http_url)
    |> result.replace_error(ConnectFailed("Bad URL: " <> url)),
  )
  let req = request.set_header(req, "sec-websocket-protocol", "json")
  actor.new_with_initialiser(timeout + 1000, fn(self) {
    // the WebSocket actor is linked to this one. Trap its exit, and reconnect.
    process.trap_exits(True)
    let state =
      State(
        self:,
        request: req,
        timeout:,
        socket: None,
        generation: 0,
        attempts: 0,
        next_id: 1,
        pending: dict.new(),
        auth: None,
        database: None,
        lives: dict.new(),
        handles: dict.new(),
      )
    use socket <- result.map(open_socket(state, 1))
    let selector =
      process.new_selector()
      |> process.select(self)
      |> process.select_trapped_exits(fn(exit) { SocketExited(exit.pid) })
    actor.initialised(State(..state, socket: Some(socket), generation: 1))
    |> actor.selecting(selector)
    |> actor.returning(self)
  })
  |> actor.on_message(handle)
  |> actor.start
  |> result.map(fn(started) { Connection(started.data, timeout) })
  |> result.map_error(fn(e) { ConnectFailed(string.inspect(e)) })
}

/// Close the connection. It does not open again.
pub fn close(conn: Connection) -> Nil {
  process.send(conn.subject, Close)
}

/// Sign in. Returns the token that SurrealDB gives for the session.
/// After a reconnect, the connection signs in again with the same credentials.
pub fn signin(
  conn: Connection,
  credentials: Credentials,
) -> Result(String, Error) {
  use token <- result.try(call(
    conn,
    "signin",
    signin_params(credentials),
    SetAuth(SigninWith(credentials)),
  ))
  decode.run(token, decode.string) |> result.map_error(UnexpectedResponse)
}

/// Use a token (a JWT) for this connection. Your server can sign one for a user
/// with the key of a `DEFINE ACCESS ... TYPE RECORD WITH JWT`. Then the table
/// permissions apply to this connection. After a reconnect, the connection
/// uses the same token again, so it must not have expired.
pub fn authenticate(conn: Connection, token: String) -> Result(Nil, Error) {
  call(
    conn,
    "authenticate",
    json.preprocessed_array([json.string(token)]),
    SetAuth(WithToken(token)),
  )
  |> result.replace(Nil)
}

/// Select the namespace and the database for the next queries.
pub fn select_database(
  conn: Connection,
  namespace: String,
  database: String,
) -> Result(Nil, Error) {
  call(
    conn,
    "use",
    use_params(namespace, database),
    SetDatabase(namespace, database),
  )
  |> result.replace(Nil)
}

/// Run SurrealQL. Returns the result of each statement, in order.
/// If a statement fails, the error names it. In a failed transaction, the
/// error names the statement that caused the failure.
///
/// Variables are JSON. A JSON string never becomes a record id, so write
/// `type::record($id)` in the query when a variable holds one.
pub fn query(
  conn: Connection,
  sql: String,
  variables: List(#(String, Json)),
) -> Result(List(Dynamic), Error) {
  call(conn, "query", query_params(sql, variables), Plain)
  |> result.try(statement_results)
}

/// Run SurrealQL and decode the result of the last statement.
pub fn query_one(
  conn: Connection,
  sql: String,
  variables: List(#(String, Json)),
  decoder: decode.Decoder(a),
) -> Result(a, Error) {
  use results <- result.try(query(conn, sql, variables))
  use last <- result.try(
    list.last(results) |> result.replace_error(UnexpectedResponse([])),
  )
  decode.run(last, decoder) |> result.map_error(UnexpectedResponse)
}

/// Start a live query, for example `LIVE SELECT * FROM txn`. Each change goes
/// to `subscriber`. Returns the live query id for `kill`.
/// SurrealDB v4 refuses a live query on a table that does not exist.
pub fn live(
  conn: Connection,
  sql: String,
  variables: List(#(String, Json)),
  subscriber: Subject(Notification),
) -> Result(String, Error) {
  call(
    conn,
    "query",
    query_params(sql, variables),
    StartLive(sql, variables, subscriber),
  )
  |> result.try(fn(result) {
    case statement_results(result) {
      Error(e) -> Error(e)
      Ok(_) ->
        live_id_of(result) |> result.replace_error(UnexpectedResponse([]))
    }
  })
}

/// Stop a live query.
pub fn kill(conn: Connection, live_id: String) -> Result(Nil, Error) {
  // the actor puts in the id that the server uses now
  call(conn, "kill", json.null(), StopLive(live_id)) |> result.replace(Nil)
}

/// Decode a record id, which JSON sends as text like `user:hafidz`.
pub fn record_id() -> decode.Decoder(RecordId) {
  use text <- decode.then(decode.string)
  case parse_record_id(text) {
    Ok(id) -> decode.success(id)
    Error(_) -> decode.failure(RecordId("", ""), "RecordId")
  }
}

/// Decode a datetime, which JSON sends as RFC 3339 text.
pub fn datetime() -> decode.Decoder(Timestamp) {
  use text <- decode.then(decode.string)
  case timestamp.parse_rfc3339(text) {
    Ok(time) -> decode.success(time)
    Error(_) -> decode.failure(timestamp.system_time(), "Timestamp")
  }
}

/// Split `table:key`. SurrealDB puts a key with special characters
/// between backticks or ⟨ ⟩, and this removes them.
pub fn parse_record_id(text: String) -> Result(RecordId, Nil) {
  use #(table, key) <- result.try(string.split_once(text, ":"))
  let key = case key {
    "`" <> rest -> string.drop_end(rest, 1)
    "⟨" <> rest -> string.drop_end(rest, 1)
    _ -> key
  }
  case table, key {
    "", _ | _, "" -> Error(Nil)
    _, _ -> Ok(RecordId(table:, key:))
  }
}

// --- The connection actor ---------------------------------------------------
//
// The connection actor owns the session: credentials, database, live queries,
// and the calls that wait for an answer. A second actor (stratus) owns the
// WebSocket. When the WebSocket closes, the connection actor opens a new one
// and replays the session on it.

type Reply =
  Subject(Result(Dynamic, Error))

/// Messages to the connection actor.
pub opaque type Message {
  Request(method: String, params: Json, kind: Kind, reply: Reply)
  Frame(generation: Int, text: String)
  SocketClosed(generation: Int)
  SocketExited(pid: Pid)
  Reconnect
  Close
}

/// What a call changes in the session when it works.
type Kind {
  Plain
  SetAuth(Auth)
  SetDatabase(namespace: String, database: String)
  StartLive(
    sql: String,
    variables: List(#(String, Json)),
    subscriber: Subject(Notification),
  )
  StopLive(handle: String)
  /// The connection actor starts a live query again after a reconnect.
  ReplayLive(handle: String)
}

type Auth {
  SigninWith(Credentials)
  WithToken(String)
}

type Socket {
  Socket(subject: Subject(stratus.InternalMessage(SocketMessage)), pid: Pid)
}

type SocketMessage {
  SendText(String)
  CloseSocket
}

type Pending {
  Pending(kind: Kind, reply: Option(Reply))
}

type Live {
  Live(
    sql: String,
    variables: List(#(String, Json)),
    subscriber: Subject(Notification),
    server_id: Option(String),
  )
}

type State {
  State(
    self: Subject(Message),
    request: Request(String),
    timeout: Int,
    socket: Option(Socket),
    /// Each WebSocket gets a new number, so messages from an old one are ignored.
    generation: Int,
    attempts: Int,
    next_id: Int,
    pending: Dict(Int, Pending),
    auth: Option(Auth),
    database: Option(#(String, String)),
    /// Live queries by the id that `live` returned (the handle).
    lives: Dict(String, Live),
    /// The handle for each live query id that the server uses now.
    handles: Dict(String, String),
  )
}

fn call(
  conn: Connection,
  method: String,
  params: Json,
  kind: Kind,
) -> Result(Dynamic, Error) {
  let reply = process.new_subject()
  process.send(conn.subject, Request(method:, params:, kind:, reply:))
  // ponytail: an answer that comes after the timeout stays in the caller's
  // mailbox. Add a cancel message if long-lived callers time out often.
  case process.receive(reply, conn.timeout) {
    Ok(outcome) -> outcome
    Error(_) -> Error(Timeout)
  }
}

fn handle(state: State, message: Message) -> actor.Next(State, Message) {
  case message {
    Request(kind: StopLive(handle), reply:, ..) -> {
      let server_id =
        dict.get(state.lives, handle)
        |> result.try(fn(live) { option.to_result(live.server_id, Nil) })
      let state = forget_live(state, handle)
      case server_id, state.socket {
        Ok(server_id), Some(_) ->
          actor.continue(send(
            state,
            "kill",
            json.preprocessed_array([json.string(server_id)]),
            Pending(StopLive(handle), Some(reply)),
          ))
        // no WebSocket: the server forgot the live query already
        _, _ -> {
          process.send(reply, Ok(dynamic.nil()))
          actor.continue(state)
        }
      }
    }
    Request(method:, params:, kind:, reply:) ->
      case state.socket {
        Some(_) ->
          actor.continue(send(state, method, params, Pending(kind, Some(reply))))
        None -> {
          process.send(reply, Error(Closed))
          actor.continue(state)
        }
      }
    Frame(generation:, text:) if generation == state.generation ->
      actor.continue(route(state, text))
    Frame(..) -> actor.continue(state)
    SocketClosed(generation:) if generation == state.generation ->
      actor.continue(disconnected(state))
    SocketClosed(..) -> actor.continue(state)
    SocketExited(pid:) ->
      case state.socket {
        Some(socket) if socket.pid == pid -> actor.continue(disconnected(state))
        _ -> actor.continue(state)
      }
    Reconnect -> actor.continue(reconnect(state))
    Close -> {
      case state.socket {
        Some(socket) ->
          process.send(socket.subject, stratus.to_user_message(CloseSocket))
        None -> Nil
      }
      fail_pending(state)
      actor.stop()
    }
  }
}

/// Send one RPC call on the WebSocket, and remember who waits for the answer.
fn send(state: State, method: String, params: Json, pending: Pending) -> State {
  let id = state.next_id
  case state.socket {
    Some(socket) -> {
      let frame =
        json.object([
          #("id", json.int(id)),
          #("method", json.string(method)),
          #("params", params),
        ])
        |> json.to_string
      process.send(socket.subject, stratus.to_user_message(SendText(frame)))
    }
    None -> Nil
  }
  State(
    ..state,
    next_id: id + 1,
    pending: dict.insert(state.pending, id, pending),
  )
}

/// The WebSocket closed. Fail the waiting calls, and try again soon.
fn disconnected(state: State) -> State {
  fail_pending(state)
  process.send_after(state.self, backoff(state.attempts), Reconnect)
  // the server forgot the live queries, so their old ids mean nothing now
  let lives =
    dict.map_values(state.lives, fn(_, live) { Live(..live, server_id: None) })
  State(..state, socket: None, pending: dict.new(), lives:, handles: dict.new())
}

// ponytail: if a replayed call fails (for example an expired token), the next
// user calls get that error from SurrealDB. Nothing retries the replay.
/// Open a new WebSocket and replay the session. SurrealDB answers the calls
/// on one WebSocket in order, so a user call after the replay sees its result.
fn reconnect(state: State) -> State {
  case state.socket {
    Some(_) -> state
    None -> {
      let generation = state.generation + 1
      case open_socket(state, generation) {
        Error(_) -> {
          process.send_after(state.self, backoff(state.attempts + 1), Reconnect)
          State(..state, generation:, attempts: state.attempts + 1)
        }
        Ok(socket) -> {
          let state =
            State(..state, socket: Some(socket), generation:, attempts: 0)
          let state = case state.auth {
            Some(SigninWith(credentials)) ->
              send(
                state,
                "signin",
                signin_params(credentials),
                Pending(Plain, None),
              )
            Some(WithToken(token)) ->
              send(
                state,
                "authenticate",
                json.preprocessed_array([json.string(token)]),
                Pending(Plain, None),
              )
            None -> state
          }
          let state = case state.database {
            Some(#(namespace, database)) ->
              send(
                state,
                "use",
                use_params(namespace, database),
                Pending(Plain, None),
              )
            None -> state
          }
          dict.fold(state.lives, state, fn(state, handle, live) {
            send(
              state,
              "query",
              query_params(live.sql, live.variables),
              Pending(ReplayLive(handle), None),
            )
          })
        }
      }
    }
  }
}

fn open_socket(state: State, generation: Int) -> Result(Socket, String) {
  let self = state.self
  stratus.new(state.request, Nil)
  |> stratus.with_connect_timeout(state.timeout)
  |> stratus.on_message(fn(socket_state, message, conn) {
    case message {
      stratus.Text(text) -> {
        process.send(self, Frame(generation:, text:))
        stratus.continue(socket_state)
      }
      stratus.User(SendText(text)) -> {
        // a failed send closes the socket, and on_close reports it
        let _ = stratus.send_text_message(conn, text)
        stratus.continue(socket_state)
      }
      stratus.User(CloseSocket) -> {
        let _ = stratus.close(conn, stratus.Normal(<<>>))
        stratus.stop()
      }
      stratus.Binary(_) -> stratus.continue(socket_state)
    }
  })
  |> stratus.on_close(fn(_, _) { process.send(self, SocketClosed(generation)) })
  |> stratus.start
  |> result.map(fn(started) { Socket(started.data, started.pid) })
  |> result.map_error(string.inspect)
}

fn fail_pending(state: State) -> Nil {
  dict.each(state.pending, fn(_, pending) {
    case pending.reply {
      Some(reply) -> process.send(reply, Error(Closed))
      None -> Nil
    }
  })
}

/// 100 ms, then double each time, up to 5 seconds.
fn backoff(attempts: Int) -> Int {
  int.min(5000, 100 * int.bitwise_shift_left(1, int.min(attempts, 6)))
}

/// Send an answer to the caller that waits for it, or a notification to the
/// subscriber of its live query.
fn route(state: State, text: String) -> State {
  case json.parse(text, response_decoder()) {
    Ok(#(id, outcome)) ->
      case dict.get(state.pending, id) {
        Ok(Pending(kind:, reply:)) -> {
          let state = State(..state, pending: dict.delete(state.pending, id))
          // change the session before the caller gets control
          let state = case outcome {
            Ok(result) -> apply(state, kind, result)
            Error(_) -> state
          }
          case reply {
            Some(reply) -> process.send(reply, outcome)
            None -> Nil
          }
          state
        }
        Error(_) -> state
      }
    Error(_) ->
      case json.parse(text, notification_decoder()) {
        Ok(Change(live_id: server_id, ..) as change) -> {
          let found =
            dict.get(state.handles, server_id)
            |> result.try(fn(handle) {
              dict.get(state.lives, handle)
              |> result.map(fn(live) { #(handle, live) })
            })
          case found {
            Ok(#(handle, live)) ->
              process.send(live.subscriber, Change(..change, live_id: handle))
            Error(_) -> Nil
          }
          state
        }
        _ -> state
      }
  }
}

/// What a call that worked changes in the session.
fn apply(state: State, kind: Kind, result: Dynamic) -> State {
  case kind {
    Plain | StopLive(_) -> state
    SetAuth(auth) -> State(..state, auth: Some(auth))
    SetDatabase(namespace, database) ->
      State(..state, database: Some(#(namespace, database)))
    StartLive(sql:, variables:, subscriber:) ->
      case live_id_of(result) {
        // the first server id becomes the handle, and it never changes
        Ok(server_id) ->
          State(
            ..state,
            lives: dict.insert(
              state.lives,
              server_id,
              Live(sql:, variables:, subscriber:, server_id: Some(server_id)),
            ),
            handles: dict.insert(state.handles, server_id, server_id),
          )
        Error(_) -> state
      }
    ReplayLive(handle) ->
      case dict.get(state.lives, handle), live_id_of(result) {
        Ok(live), Ok(server_id) -> {
          process.send(live.subscriber, Resumed(handle))
          State(
            ..state,
            lives: dict.insert(
              state.lives,
              handle,
              Live(..live, server_id: Some(server_id)),
            ),
            handles: dict.insert(state.handles, server_id, handle),
          )
        }
        _, _ -> state
      }
  }
}

fn forget_live(state: State, handle: String) -> State {
  let server_id =
    dict.get(state.lives, handle)
    |> result.try(fn(live) { option.to_result(live.server_id, Nil) })
  State(
    ..state,
    lives: dict.delete(state.lives, handle),
    handles: case server_id {
      Ok(server_id) -> dict.delete(state.handles, server_id)
      Error(_) -> state.handles
    },
  )
}

fn response_decoder() -> decode.Decoder(#(Int, Result(Dynamic, Error))) {
  let rpc_error = {
    use code <- decode.field("code", decode.int)
    use message <- decode.field("message", decode.string)
    decode.success(Error(RpcError(code:, message:)))
  }
  use id <- decode.field("id", decode.int)
  use outcome <- decode.then(
    decode.one_of(decode.at(["error"], rpc_error), [
      decode.optional_field(
        "result",
        dynamic.nil(),
        decode.dynamic,
        decode.success,
      )
      |> decode.map(Ok),
    ]),
  )
  decode.success(#(id, outcome))
}

fn notification_decoder() -> decode.Decoder(Notification) {
  use live_id <- decode.subfield(["result", "id"], decode.string)
  use action <- decode.subfield(["result", "action"], decode.string)
  use record <- decode.subfield(["result", "record"], record_id())
  use result <- decode.subfield(["result", "result"], decode.dynamic)
  let action = case action {
    "CREATE" -> Create
    "UPDATE" -> Update
    "DELETE" -> Delete
    other -> OtherAction(other)
  }
  decode.success(Change(live_id:, action:, record:, result:))
}

/// The live query id from the answer to a `LIVE SELECT` query.
fn live_id_of(result: Dynamic) -> Result(String, Nil) {
  case decode.run(result, decode.list(decode.at(["result"], decode.string))) {
    Ok([live_id]) -> Ok(live_id)
    _ -> Error(Nil)
  }
}

fn signin_params(credentials: Credentials) -> Json {
  let params = case credentials {
    Root(user:, pass:) ->
      json.object([#("user", json.string(user)), #("pass", json.string(pass))])
    Database(namespace:, database:, user:, pass:) ->
      json.object([
        #("NS", json.string(namespace)),
        #("DB", json.string(database)),
        #("user", json.string(user)),
        #("pass", json.string(pass)),
      ])
    Record(namespace:, database:, access:, variables:) ->
      json.object([
        #("NS", json.string(namespace)),
        #("DB", json.string(database)),
        #("AC", json.string(access)),
        ..variables
      ])
  }
  json.preprocessed_array([params])
}

fn use_params(namespace: String, database: String) -> Json {
  json.preprocessed_array([json.string(namespace), json.string(database)])
}

fn query_params(sql: String, variables: List(#(String, Json))) -> Json {
  json.preprocessed_array([json.string(sql), json.object(variables)])
}

fn statement_results(result: Dynamic) -> Result(List(Dynamic), Error) {
  let statement = {
    use status <- decode.field("status", decode.string)
    use result <- decode.field("result", decode.dynamic)
    decode.success(#(status, result))
  }
  use statements <- result.try(
    decode.run(result, decode.list(statement))
    |> result.map_error(UnexpectedResponse),
  )
  let outcomes =
    list.index_map(statements, fn(statement, index) {
      case statement {
        #("OK", value) -> Ok(value)
        #(_, value) ->
          Error(StatementError(
            index:,
            message: decode.run(value, decode.string) |> result.unwrap(""),
          ))
      }
    })
  case result.all(outcomes) {
    Ok(values) -> Ok(values)
    // In a failed transaction, the other statements only say that they did
    // not run. Report the statement that caused the failure.
    Error(first) ->
      list.find_map(outcomes, fn(outcome) {
        case outcome {
          Error(StatementError(message:, ..) as cause) ->
            case is_cascade(message) {
              True -> Error(Nil)
              False -> Ok(cause)
            }
          _ -> Error(Nil)
        }
      })
      |> result.unwrap(first)
      |> Error
  }
}

fn is_cascade(message: String) -> Bool {
  string.starts_with(
    message,
    "The query was not executed due to a failed transaction",
  )
  || string.starts_with(message, "Cannot COMMIT")
}
