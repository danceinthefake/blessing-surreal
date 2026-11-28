import gleam/bit_array
import gleam/bytes_tree.{type BytesTree}
import gleam/crypto
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process.{type Subject}
import gleam/http.{type Scheme, Http, Https}
import gleam/http/request.{type Request}
import gleam/http/response.{type Response}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/result
import gleam/string
import gramps/http as gramps_http
import gramps/websocket.{
  type Frame, BinaryFrame, CloseFrame, Complete, Continuation, Control, Data,
  Incomplete, Normal, PingFrame, PongFrame, TextFrame,
}

type RawSocket

pub type Command {
  SendText(String)
  Close
}

type InternalMessage {
  Command(Command)
  SocketData(BitArray)
  SocketClosed
}

type State {
  State(
    scheme: Scheme,
    socket: RawSocket,
    buffer: BitArray,
    incomplete: Option(Frame),
    on_text: fn(String) -> Nil,
    on_close: fn() -> Nil,
  )
}

@external(erlang, "blessing_surreal_ws_ffi", "connect")
fn ffi_connect(
  scheme: Scheme,
  host: String,
  port: Int,
  timeout: Int,
) -> Result(RawSocket, String)

@external(erlang, "blessing_surreal_ws_ffi", "send")
fn ffi_send(
  scheme: Scheme,
  socket: RawSocket,
  data: BytesTree,
) -> Result(Nil, String)

@external(erlang, "blessing_surreal_ws_ffi", "recv")
fn ffi_recv(
  scheme: Scheme,
  socket: RawSocket,
  timeout: Int,
) -> Result(BitArray, String)

@external(erlang, "blessing_surreal_ws_ffi", "set_active_once")
fn ffi_set_active_once(scheme: Scheme, socket: RawSocket) -> Result(Nil, String)

@external(erlang, "blessing_surreal_ws_ffi", "close")
fn ffi_close(scheme: Scheme, socket: RawSocket) -> Nil

pub fn start(
  req: Request(String),
  timeout: Int,
  on_text: fn(String) -> Nil,
  on_close: fn() -> Nil,
) -> Result(actor.Started(Subject(Command)), String) {
  let init_timeout = int.max(timeout + 1000, 5000)
  actor.new_with_initialiser(init_timeout, fn(self) {
    use #(scheme, socket, rest) <- result.try(handshake(req, timeout))
    let commands = process.new_subject()
    let selector = build_selector(self, commands)
    let state =
      State(
        scheme:,
        socket:,
        buffer: <<>>,
        incomplete: None,
        on_text:,
        on_close:,
      )
    case rest {
      <<>> -> Nil
      _ -> process.send(self, SocketData(rest))
    }
    use _ <- result.try(
      ffi_set_active_once(scheme, socket)
      |> result.map_error(fn(reason) {
        ffi_close(scheme, socket)
        reason
      }),
    )
    actor.initialised(state)
    |> actor.selecting(selector)
    |> actor.returning(commands)
    |> Ok
  })
  |> actor.on_message(handle)
  |> actor.start
  |> result.map_error(fn(err) {
    case err {
      actor.InitFailed(reason) -> reason
      actor.InitTimeout -> "WebSocket handshake timed out"
      actor.InitExited(reason) -> string.inspect(reason)
    }
  })
}

fn build_selector(
  self: Subject(InternalMessage),
  commands: Subject(Command),
) -> process.Selector(InternalMessage) {
  let tcp_data_decoder = {
    use data <- decode.field(2, decode.bit_array)
    decode.success(SocketData(data))
  }
  process.new_selector()
  |> process.select(self)
  |> process.select_map(commands, Command)
  |> process.select_record(atom.create("tcp"), 2, fn(dyn) {
    case decode.run(dyn, tcp_data_decoder) {
      Ok(msg) -> msg
      Error(_) -> SocketClosed
    }
  })
  |> process.select_record(atom.create("ssl"), 2, fn(dyn) {
    case decode.run(dyn, tcp_data_decoder) {
      Ok(msg) -> msg
      Error(_) -> SocketClosed
    }
  })
  |> process.select_record(atom.create("tcp_closed"), 1, fn(_) { SocketClosed })
  |> process.select_record(atom.create("ssl_closed"), 1, fn(_) { SocketClosed })
  |> process.select_record(atom.create("tcp_error"), 2, fn(_) { SocketClosed })
  |> process.select_record(atom.create("ssl_error"), 2, fn(_) { SocketClosed })
}

fn handle(
  state: State,
  message: InternalMessage,
) -> actor.Next(State, InternalMessage) {
  case message {
    Command(SendText(text)) -> {
      let frame =
        websocket.encode_text_frame(
          text,
          None,
          Some(crypto.strong_random_bytes(4)),
        )
      case ffi_send(state.scheme, state.socket, frame) {
        Ok(Nil) -> actor.continue(state)
        Error(_) -> close_and_notify(state)
      }
    }
    Command(Close) -> {
      let frame =
        websocket.encode_close_frame(
          Normal(<<>>),
          Some(crypto.strong_random_bytes(4)),
        )
      let _ = ffi_send(state.scheme, state.socket, frame)
      ffi_close(state.scheme, state.socket)
      actor.stop()
    }
    SocketClosed -> close_and_notify(state)
    SocketData(bits) -> handle_data(state, bits)
  }
}

fn handle_data(
  state: State,
  bits: BitArray,
) -> actor.Next(State, InternalMessage) {
  let #(parsed, rest) =
    websocket.decode_many_frames(bit_array.append(state.buffer, bits), None, [])
  case aggregate_frames(parsed, state.incomplete, []) {
    Error(Nil) -> close_and_notify(state)
    Ok(#(frames, incomplete)) ->
      case process_frames(state, frames) {
        Ok(Nil) ->
          case ffi_set_active_once(state.scheme, state.socket) {
            Ok(Nil) -> actor.continue(State(..state, buffer: rest, incomplete:))
            Error(_) -> close_and_notify(state)
          }
        Error(Nil) -> close_and_notify(state)
      }
  }
}

fn process_frames(state: State, frames: List(Frame)) -> Result(Nil, Nil) {
  case frames {
    [] -> Ok(Nil)
    [Data(TextFrame(payload)), ..rest] -> {
      case bit_array.to_string(payload) {
        Ok(text) -> state.on_text(text)
        Error(Nil) -> Nil
      }
      process_frames(state, rest)
    }
    [Data(BinaryFrame(_)), ..rest] -> process_frames(state, rest)
    [Control(PingFrame(payload)), ..rest] -> {
      let pong =
        websocket.encode_pong_frame(
          payload,
          Some(crypto.strong_random_bytes(4)),
        )
      case ffi_send(state.scheme, state.socket, pong) {
        Ok(Nil) -> process_frames(state, rest)
        Error(_) -> Error(Nil)
      }
    }
    [Control(PongFrame(_)), ..rest] -> process_frames(state, rest)
    [Control(CloseFrame(_)), ..] -> {
      let frame =
        websocket.encode_close_frame(
          Normal(<<>>),
          Some(crypto.strong_random_bytes(4)),
        )
      let _ = ffi_send(state.scheme, state.socket, frame)
      Error(Nil)
    }
    [Continuation(..), ..] -> Error(Nil)
  }
}

fn close_and_notify(state: State) -> actor.Next(State, InternalMessage) {
  ffi_close(state.scheme, state.socket)
  state.on_close()
  actor.stop()
}

/// Join fragmented frames while preserving any still-incomplete frame across
/// socket reads. RFC 6455 allows control frames between fragments.
pub fn aggregate_frames(
  frames: List(websocket.ParsedFrame),
  previous: Option(Frame),
  joined: List(Frame),
) -> Result(#(List(Frame), Option(Frame)), Nil) {
  case frames, previous {
    [], prev -> Ok(#(list.reverse(joined), prev))
    [Complete(Control(ctrl)), ..rest], prev ->
      aggregate_frames(rest, prev, [Control(ctrl), ..joined])
    [Complete(Continuation(payload: data, ..)), ..rest], Some(prev) ->
      aggregate_frames(rest, None, [append_frame(prev, data), ..joined])
    [Incomplete(Continuation(payload: data, ..)), ..rest], Some(prev) ->
      aggregate_frames(rest, Some(append_frame(prev, data)), joined)
    [Incomplete(frame), ..rest], None ->
      aggregate_frames(rest, Some(frame), joined)
    [Complete(frame), ..rest], None ->
      aggregate_frames(rest, None, [frame, ..joined])
    _, _ -> Error(Nil)
  }
}

fn append_frame(left: Frame, data: BitArray) -> Frame {
  case left {
    Data(TextFrame(payload)) -> Data(TextFrame(<<payload:bits, data:bits>>))
    Data(BinaryFrame(payload)) -> Data(BinaryFrame(<<payload:bits, data:bits>>))
    other -> other
  }
}

fn handshake(
  req: Request(String),
  timeout: Int,
) -> Result(#(Scheme, RawSocket, BitArray), String) {
  let port = case req.port, req.scheme {
    Some(port), _ -> port
    None, Http -> 80
    None, Https -> 443
  }
  use socket <- result.try(ffi_connect(req.scheme, req.host, port, timeout))
  let key = websocket.make_client_key()
  let path = case req.path, req.query {
    "", None -> "/"
    "", Some(q) -> "/?" <> q
    p, None -> p
    p, Some(q) -> p <> "?" <> q
  }
  let host_header = case req.port {
    Some(p) -> req.host <> ":" <> int.to_string(p)
    None -> req.host
  }
  let extra_headers =
    list.map(req.headers, fn(h) { h.0 <> ": " <> h.1 <> "\r\n" })
    |> string.concat
  let upgrade_request =
    "GET "
    <> path
    <> " HTTP/1.1\r\n"
    <> "Host: "
    <> host_header
    <> "\r\n"
    <> "Upgrade: websocket\r\n"
    <> "Connection: Upgrade\r\n"
    <> "Sec-WebSocket-Key: "
    <> key
    <> "\r\n"
    <> "Sec-WebSocket-Version: 13\r\n"
    <> extra_headers
    <> "\r\n"
  let outcome = {
    use _ <- result.try(ffi_send(
      req.scheme,
      socket,
      bytes_tree.from_string(upgrade_request),
    ))
    use #(resp, rest) <- result.try(
      read_handshake_response(req.scheme, socket, timeout, <<>>),
    )
    case resp.status {
      101 -> {
        let expected = websocket.parse_websocket_key(key)
        let accept =
          list.find_map(resp.headers, fn(h) {
            case string.lowercase(h.0) == "sec-websocket-accept" {
              True -> Ok(h.1)
              False -> Error(Nil)
            }
          })
        case accept {
          Ok(value) if value == expected -> Ok(#(req.scheme, socket, rest))
          _ -> Error("Invalid Sec-WebSocket-Accept header")
        }
      }
      status ->
        Error("WebSocket upgrade failed with HTTP " <> int.to_string(status))
    }
  }
  case outcome {
    Ok(ok) -> Ok(ok)
    Error(reason) -> {
      ffi_close(req.scheme, socket)
      Error(reason)
    }
  }
}

fn read_handshake_response(
  scheme: Scheme,
  socket: RawSocket,
  timeout: Int,
  buffer: BitArray,
) -> Result(#(Response(Nil), BitArray), String) {
  use chunk <- result.try(ffi_recv(scheme, socket, timeout))
  let data = bit_array.append(buffer, chunk)
  case gramps_http.read_response(data) {
    Ok(result) -> Ok(result)
    Error(gramps_http.More(..)) ->
      read_handshake_response(scheme, socket, timeout, data)
    Error(err) ->
      Error("Invalid HTTP upgrade response: " <> string.inspect(err))
  }
}
