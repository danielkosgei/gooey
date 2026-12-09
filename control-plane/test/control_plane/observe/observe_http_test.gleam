//// The query API over real HTTP: the listener, its routes, and the event
//// stream of new snapshots.
////
//// These write committed rows, not a test transaction: the listener's
//// connections cannot see uncommitted data. Each test uses VM ids of its own
//// and deletes them when done.

import control_plane/observe/fixtures.{snap}
import control_plane/observe/http as observe_http
import control_plane/observe/snapshot
import control_plane/observe/store
import control_plane/persistence/db
import gleam/dynamic.{type Dynamic}
import gleam/erlang/process.{type Pid, type Subject}
import gleam/option.{None}
import gleam/string
import pog

@external(erlang, "observe_http_test_ffi", "request")
fn request(port: Int, raw: String) -> String

@external(erlang, "observe_http_test_ffi", "read_for")
fn read_for(port: Int, raw: String, millis: Int) -> String

@external(erlang, "gleam_stdlib", "identity")
fn as_pid(value: Dynamic) -> Pid

fn get_request(path: String) -> String {
  "GET " <> path <> " HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n"
}

fn stream_request(path: String, last_event_id: String) -> String {
  "GET "
  <> path
  <> " HTTP/1.1\r\nHost: 127.0.0.1\r\nAccept: text/event-stream\r\nLast-Event-ID: "
  <> last_event_id
  <> "\r\n\r\n"
}

/// The body of a plain HTTP response: what follows the blank line.
fn body_of(response: String) -> String {
  let assert Ok(#(_headers, body)) = string.split_once(response, "\r\n\r\n")
  body
}

fn delete_rows(conn: pog.Connection, vm_id: String) -> Nil {
  let assert Ok(_) =
    pog.query("delete from observe_samples where vm_id = $1")
    |> pog.parameter(pog.text(vm_id))
    |> pog.execute(conn)
  let assert Ok(_) =
    pog.query("delete from observe_snapshots where vm_id = $1")
    |> pog.parameter(pog.text(vm_id))
    |> pog.execute(conn)
  Nil
}

pub fn the_listener_answers_routes_over_http_test() {
  let pool_name = process.new_name("observe_http_test_db")
  let config = db.config_from_env(pool_name) |> pog.pool_size(4)
  let assert Ok(#(conn, pool)) = db.start_stoppable(config)
  let vm = "vm-http-routes"
  // The fleet looks at the real clock, so the samples are a minute old.
  let boot = store.now_ms() - 60_000
  delete_rows(conn, vm)
  let assert Ok(Nil) =
    store.write(conn, [#(vm, snap(1, boot)), #(vm, snap(2, boot))])

  let assert Ok(#(owner, port)) =
    observe_http.listen(
      conn,
      process.new_subject(),
      observe_http.Config(bind: "127.0.0.1", port: 0, web_root: None),
    )

  let fleet = request(port, get_request("/observe/vms"))
  assert string.contains(fleet, "HTTP/1.1 200")
  assert string.contains(fleet, "\"vm_id\":\"" <> vm <> "\"")

  let latest = request(port, get_request("/observe/vms/" <> vm <> "/latest"))
  assert string.contains(latest, "HTTP/1.1 200")
  assert snapshot.decode(body_of(latest)) == Ok(snap(2, boot))

  let poll =
    request(
      port,
      get_request(
        "/observe/vms/"
        <> vm
        <> "/snapshots?boot="
        <> string.inspect(boot)
        <> "&after=1",
      ),
    )
  assert string.contains(poll, "HTTP/1.1 200")
  assert string.contains(body_of(poll), "\"cursor\"")

  assert string.contains(request(port, get_request("/nope")), "HTTP/1.1 404")
  assert string.contains(
    request(
      port,
      "POST /observe/vms HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\nContent-Length: 0\r\n\r\n",
    ),
    "HTTP/1.1 405",
  )

  process.send_exit(as_pid(owner))
  delete_rows(conn, vm)
  db.stop(pool)
}

pub fn an_open_event_stream_delivers_snapshots_as_they_arrive_test() {
  let pool_name = process.new_name("observe_http_stream_db")
  let config = db.config_from_env(pool_name) |> pog.pool_size(4)
  let assert Ok(#(conn, pool)) = db.start_stoppable(config)
  let vm = "vm-http-stream"
  let boot = store.now_ms() - 60_000
  delete_rows(conn, vm)
  let assert Ok(Nil) =
    store.write(conn, [#(vm, snap(1, boot)), #(vm, snap(2, boot))])

  let assert Ok(#(owner, port)) =
    observe_http.listen(
      conn,
      process.new_subject(),
      observe_http.Config(bind: "127.0.0.1", port: 0, web_root: None),
    )

  // A reader that has seen seq 1 and is waiting for what comes next.
  let path = "/observe/vms/" <> vm <> "/events"
  let reply: Subject(String) = process.new_subject()
  let _ =
    process.spawn(fn() {
      process.send(
        reply,
        read_for(port, stream_request(path, string.inspect(boot) <> ".1"), 4000),
      )
    })
  // Seq 2 is already there, and seq 3 is written while the reader waits.
  process.sleep(500)
  let assert Ok(Nil) = store.write(conn, [#(vm, snap(3, boot))])
  let assert Ok(received) = process.receive(reply, 10_000)

  assert string.contains(received, "HTTP/1.1 200")
  assert string.contains(received, "text/event-stream")
  assert string.contains(received, "id: " <> string.inspect(boot) <> ".2")
  assert string.contains(received, "id: " <> string.inspect(boot) <> ".3")
  assert string.contains(received, "event: snapshot")

  process.send_exit(as_pid(owner))
  delete_rows(conn, vm)
  db.stop(pool)
}
