//// These tests need SurrealDB on port 8200. Start it with `docker compose up -d`.

import blessing_surreal as surreal
import gleam/bit_array
import gleam/crypto
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/json
import gleam/string
import gleeunit

const url = "ws://localhost:8200/rpc"

pub fn main() -> Nil {
  gleeunit.main()
}

/// A root connection on a new database, so the tests do not share data.
fn connect() -> surreal.Connection {
  let assert Ok(db) = surreal.connect(url, 5000)
  let assert Ok(_) = surreal.signin(db, surreal.Root("root", "root"))
  let name = "test_" <> int.to_string(int.random(1_000_000_000))
  let assert Ok(_) = surreal.select_database(db, "test", name)
  db
}

pub fn query_with_variables_test() {
  let db = connect()
  let assert Ok(_) =
    surreal.query(db, "CREATE txn SET category = $c, amount = $a", [
      #("c", json.string("food")),
      #("a", json.int(25)),
    ])
  let assert Ok([25]) =
    surreal.query_one(
      db,
      "SELECT VALUE amount FROM txn WHERE category = $c",
      [#("c", json.string("food"))],
      decode.list(decode.int),
    )
  surreal.close(db)
}

pub fn failed_statement_names_its_index_test() {
  let db = connect()
  let assert Error(surreal.StatementError(index: 1, message:)) =
    surreal.query(db, "RETURN 1; THROW \"boom\"; RETURN 2;", [])
  let assert True = string.contains(message, "boom")
  surreal.close(db)
}

pub fn failed_transaction_reports_the_cause_test() {
  let db = connect()
  let assert Ok(_) = surreal.query(db, "CREATE t:a SET n = 1", [])
  let assert Error(surreal.StatementError(index: 2, message:)) =
    surreal.query(
      db,
      "BEGIN; CREATE t:b SET n = 1; CREATE t:a SET n = 2; COMMIT;",
      [],
    )
  let assert True = string.contains(message, "already exists")
  // the transaction rolled back, so t:b does not exist
  let assert Ok([]) =
    surreal.query_one(
      db,
      "SELECT VALUE n FROM t:b",
      [],
      decode.list(decode.int),
    )
  surreal.close(db)
}

pub fn wrong_password_is_an_rpc_error_test() {
  let assert Ok(db) = surreal.connect(url, 5000)
  let assert Error(surreal.RpcError(..)) =
    surreal.signin(db, surreal.Root("root", "wrong"))
  surreal.close(db)
}

/// A database user reaches its own database only.
pub fn database_user_test() {
  let admin = connect()
  let assert Ok(database) =
    surreal.query_one(admin, "RETURN session::db()", [], decode.string)
  let assert Ok(_) =
    surreal.query(
      admin,
      "DEFINE USER app ON DATABASE PASSWORD 'app-pass' ROLES OWNER",
      [],
    )
  let assert Ok(db) = surreal.connect(url, 5000)
  let assert Ok(_) =
    surreal.signin(db, surreal.Database("test", database, "app", "app-pass"))
  let assert Ok(_) = surreal.select_database(db, "test", database)
  let assert Ok(_) = surreal.query(db, "DEFINE TABLE t SCHEMALESS", [])
  // negative controls: a wrong password, and a namespace-level statement
  let assert Ok(other) = surreal.connect(url, 5000)
  let assert Error(surreal.RpcError(..)) =
    surreal.signin(other, surreal.Database("test", database, "app", "wrong"))
  let assert Error(_) = surreal.query(db, "DEFINE DATABASE other", [])
  surreal.close(admin)
  surreal.close(db)
  surreal.close(other)
}

pub fn record_ids_and_datetimes_decode_test() {
  let db = connect()
  let assert Ok(#(id, _time)) =
    surreal.query_one(
      db,
      "CREATE ONLY user:hafidz SET at = time::now() RETURN id, at",
      [],
      {
        use id <- decode.field("id", surreal.record_id())
        use at <- decode.field("at", surreal.datetime())
        decode.success(#(id, at))
      },
    )
  let assert surreal.RecordId("user", "hafidz") = id
  surreal.close(db)
}

pub fn live_query_reports_changes_until_killed_test() {
  let db = connect()
  // SurrealDB v4 refuses LIVE SELECT on a table that does not exist yet
  let assert Ok(_) = surreal.query(db, "DEFINE TABLE txn SCHEMALESS", [])
  let changes = process.new_subject()
  let assert Ok(live_id) =
    surreal.live(db, "LIVE SELECT * FROM txn", [], changes)

  let assert Ok(_) = surreal.query(db, "CREATE txn:one SET amount = 1", [])
  let assert Ok(surreal.Change(action: surreal.Create, record:, ..)) =
    process.receive(changes, 2000)
  let assert surreal.RecordId("txn", "one") = record

  let assert Ok(_) = surreal.query(db, "DELETE txn:one", [])
  let assert Ok(surreal.Change(action: surreal.Delete, ..)) =
    process.receive(changes, 2000)

  // negative control: after kill, no change arrives
  let assert Ok(_) = surreal.kill(db, live_id)
  let assert Ok(_) = surreal.query(db, "CREATE txn:two SET amount = 2", [])
  let assert Error(Nil) = process.receive(changes, 500)
  surreal.close(db)
}

/// A server signs a JWT for a user. The table permission then hides the rows
/// of other users from that connection.
pub fn authenticate_applies_table_permissions_test() {
  let admin = connect()
  let key = "test-key-0123456789abcdef0123456789abcdef"
  let assert Ok(_) =
    surreal.query(
      admin,
      "DEFINE ACCESS app ON DATABASE TYPE RECORD WITH JWT ALGORITHM HS512 KEY $key;
       DEFINE TABLE txn SCHEMALESS PERMISSIONS FULL;
       DEFINE TABLE note SCHEMALESS PERMISSIONS FOR select, create WHERE owner = $auth.id;
       CREATE note SET owner = user:a, text = 'mine';
       CREATE note SET owner = user:b, text = 'secret';
       RETURN session::db();",
      [#("key", json.string(key))],
    )
  let assert Ok(database) =
    surreal.query_one(admin, "RETURN session::db()", [], decode.string)

  let assert Ok(user) = surreal.connect(url, 5000)
  let assert Ok(_) =
    surreal.authenticate(user, jwt(key, "test", database, "app", "user:a"))
  let assert Ok(["mine"]) =
    surreal.query_one(
      user,
      "SELECT VALUE text FROM note",
      [],
      decode.list(decode.string),
    )

  // negative control: a token with a wrong signature is refused
  let assert Ok(other) = surreal.connect(url, 5000)
  let assert Error(surreal.RpcError(..)) =
    surreal.authenticate(
      other,
      jwt("wrong-key", "test", database, "app", "user:a"),
    )

  surreal.close(admin)
  surreal.close(user)
  surreal.close(other)
}

/// Restart SurrealDB under an open connection. The connection opens again,
/// signs in again, selects the database again, and starts the live query again.
pub fn reconnect_replays_the_session_test() {
  let db = connect()
  let assert Ok(_) = surreal.query(db, "DEFINE TABLE txn SCHEMALESS", [])
  let changes = process.new_subject()
  let assert Ok(live_id) =
    surreal.live(db, "LIVE SELECT * FROM txn", [], changes)

  restart_surrealdb()

  // the subscriber learns that the live query runs again, with the same id
  let assert Ok(surreal.Resumed(resumed)) = process.receive(changes, 20_000)
  let assert True = resumed == live_id

  // the session is back: no signin or select_database from the test
  let assert Ok(_) = surreal.query(db, "CREATE txn:after SET amount = 3", [])
  let assert Ok(surreal.Change(live_id: changed, action: surreal.Create, ..)) =
    process.receive(changes, 2000)
  let assert True = changed == live_id

  // negative control: kill still works with the old id
  let assert Ok(_) = surreal.kill(db, live_id)
  let assert Ok(_) = surreal.query(db, "CREATE txn:later SET amount = 4", [])
  let assert Error(Nil) = process.receive(changes, 500)
  surreal.close(db)
}

/// While the WebSocket is closed, a call fails at once with Closed.
pub fn call_while_closed_fails_fast_test() {
  let db = connect()
  stop_surrealdb()
  // wait until the connection sees the close
  process.sleep(500)
  let before = timestamp_ms()
  let assert Error(surreal.Closed) = surreal.query(db, "RETURN 1", [])
  let assert True = timestamp_ms() - before < 1000
  start_surrealdb()
  surreal.close(db)
}

@external(erlang, "blessing_surreal_test_ffi", "restart_surrealdb")
fn restart_surrealdb() -> Nil

@external(erlang, "blessing_surreal_test_ffi", "stop_surrealdb")
fn stop_surrealdb() -> Nil

@external(erlang, "blessing_surreal_test_ffi", "start_surrealdb")
fn start_surrealdb() -> Nil

@external(erlang, "erlang", "system_time")
fn system_time(unit: Unit) -> Int

type Unit {
  Millisecond
}

fn timestamp_ms() -> Int {
  system_time(Millisecond)
}

pub fn parse_record_id_test() {
  let assert Ok(surreal.RecordId("user", "hafidz")) =
    surreal.parse_record_id("user:hafidz")
  let assert Ok(surreal.RecordId("passkey", "a:b")) =
    surreal.parse_record_id("passkey:⟨a:b⟩")
  let assert Ok(surreal.RecordId("user", "x y")) =
    surreal.parse_record_id("user:`x y`")
  let assert Error(Nil) = surreal.parse_record_id("nocolon")
  let assert Error(Nil) = surreal.parse_record_id(":key")
}

fn jwt(key: String, ns: String, db: String, ac: String, id: String) -> String {
  let encode = fn(text: String) {
    bit_array.base64_url_encode(bit_array.from_string(text), False)
  }
  let header = encode("{\"alg\":\"HS512\",\"typ\":\"JWT\"}")
  let body =
    json.object([
      #("exp", json.int(4_102_444_800)),
      #("NS", json.string(ns)),
      #("DB", json.string(db)),
      #("AC", json.string(ac)),
      #("ID", json.string(id)),
    ])
    |> json.to_string
    |> encode
  let signature =
    crypto.hmac(
      bit_array.from_string(header <> "." <> body),
      crypto.Sha512,
      bit_array.from_string(key),
    )
  header <> "." <> body <> "." <> bit_array.base64_url_encode(signature, False)
}

@external(erlang, "blessing_surreal_test_ffi", "split_server")
fn split_server(size: Int) -> Int

/// A fake server sends each answer as a 64 KB first frame and a continuation
/// frame, cut across three socket reads, as a slow network can.
pub fn fragmented_answer_in_two_reads_test() {
  let port = split_server(100_000)
  let assert Ok(db) =
    surreal.connect("ws://localhost:" <> int.to_string(port) <> "/rpc", 3000)
  let assert Ok(100_000) =
    surreal.query_one(
      db,
      "RETURN 1",
      [],
      decode.string |> decode.map(string.length),
    )
  // a second answer: the kept part of the first one does not leak into it
  let assert Ok(100_000) =
    surreal.query_one(
      db,
      "RETURN 2",
      [],
      decode.string |> decode.map(string.length),
    )
}

/// SurrealDB sends an answer over 64 KB as a first frame and a continuation
/// frame.
pub fn answer_over_64_kb_test() {
  let db = connect()
  let assert Ok(200_000) =
    surreal.query_one(
      db,
      "RETURN string::repeat('x', 200000)",
      [],
      decode.string |> decode.map(string.length),
    )
  // several large answers in a row, so a kept part does not leak into the next one
  let assert Ok(70_000) =
    surreal.query_one(
      db,
      "RETURN string::repeat('y', 70000)",
      [],
      decode.string |> decode.map(string.length),
    )
  // negative control: a small answer in one frame
  let assert Ok(3) =
    surreal.query_one(
      db,
      "RETURN string::repeat('z', 3)",
      [],
      decode.string |> decode.map(string.length),
    )
}
