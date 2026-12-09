//// The query API's routes, validation and replies, against Postgres. The
//// HTTP listener is tested separately (`http_test`); these call the handler
//// directly.

import control_plane/observe/fixtures.{snap}
import control_plane/observe/query
import control_plane/observe/snapshot
import control_plane/observe/store
import control_plane/persistence/test_support.{with_db}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/string
import pog

const now = 1_800_000_000_000

const boot = 1_799_999_940_000

fn get(
  db: pog.Connection,
  path: List(String),
  params: List(#(String, String)),
) -> query.Response {
  query.handle(db, "GET", path, params, now)
}

fn seqs_at(body: String, key: String) -> List(Int) {
  let assert Ok(seqs) =
    json.parse(
      body,
      decode.at([key], decode.list(decode.at(["seq"], decode.int))),
    )
  seqs
}

fn cursor_seq(body: String) -> Int {
  let assert Ok(seq) =
    json.parse(body, decode.at(["cursor", "seq"], decode.int))
  seq
}

pub fn unknown_routes_and_other_methods_are_refused_test() {
  use db <- test_support.with_db
  assert query.handle(db, "GET", ["nope"], [], now).status == 404
  assert query.handle(db, "POST", ["observe", "vms"], [], now).status == 405
}

pub fn a_path_segment_that_is_not_a_vm_id_is_refused_test() {
  use db <- test_support.with_db
  let response = get(db, ["observe", "vms", "not%20an%20id", "latest"], [])
  assert response.status == 400
}

pub fn valid_vm_ids_are_instance_id_shaped_test() {
  assert query.valid_vm_id("3f2a9c1e-7b4d-4e8a-9f1c-2d5b6a7c8e9f")
  assert query.valid_vm_id("vm_1-a")
  assert !query.valid_vm_id("")
  assert !query.valid_vm_id("a/b")
  assert !query.valid_vm_id("a.b")
  assert !query.valid_vm_id(string.repeat("a", 65))
}

pub fn the_fleet_lists_each_recent_vm_at_its_newest_sample_test() {
  use db <- with_db
  let assert Ok(Nil) =
    store.write(db, [
      #("vm-query-fleet", snap(1, boot)),
      #("vm-query-fleet", snap(2, boot)),
    ])
  let response = get(db, ["observe", "vms"], [])
  assert response.status == 200
  let assert Ok(seqs) =
    json.parse(
      response.body,
      decode.at(["vms"], decode.list(decode.at(["seq"], decode.int))),
    )
  assert list.contains(seqs, 2)
  assert string.contains(response.body, "\"vm_id\":\"vm-query-fleet\"")
}

pub fn a_series_defaults_to_the_last_hour_in_about_240_buckets_test() {
  use db <- with_db
  let response = get(db, ["observe", "vms", "vm-query-empty", "series"], [])
  assert response.status == 200
  assert string.contains(response.body, "\"step_ms\":15000")
  assert string.contains(response.body, "\"buckets\":[]")
}

pub fn a_long_series_defaults_to_a_step_of_whole_minutes_test() {
  use db <- with_db
  // 100 000 s / 240 is 416 667 ms: rounded up to 7 minutes, which the store
  // serves from its minute rollups.
  let response =
    get(db, ["observe", "vms", "vm-query-long", "series"], [
      #("from", int.to_string(now - 100_000_000)),
      #("to", int.to_string(now)),
    ])
  assert response.status == 200
  assert string.contains(response.body, "\"step_ms\":420000")
  // Six days / 240 is 36 minutes: rounded up to 40, whole ten-minute periods.
  let response =
    get(db, ["observe", "vms", "vm-query-long", "series"], [
      #("from", int.to_string(now - 518_400_000)),
      #("to", int.to_string(now)),
    ])
  assert response.status == 200
  assert string.contains(response.body, "\"step_ms\":2400000")
}

pub fn a_series_buckets_the_requested_window_test() {
  use db <- with_db
  let assert Ok(Nil) =
    store.write(db, [
      #("vm-query-series", snap(1, boot)),
      #("vm-query-series", snap(2, boot)),
      #("vm-query-series", snap(3, boot)),
    ])
  let response =
    get(db, ["observe", "vms", "vm-query-series", "series"], [
      #("from", "1799999880000"),
      #("to", "1800000000000"),
      #("step", "60000"),
      #("metrics", "process_count"),
    ])
  assert response.status == 200
  assert string.contains(response.body, "\"samples\":3")
  assert string.contains(response.body, "\"process_count\"")
  // Only the metric asked for comes back.
  assert !string.contains(response.body, "\"memory_total\"")
}

pub fn a_series_refuses_bad_parameters_test() {
  use db <- with_db
  let path = ["observe", "vms", "vm-query-bad", "series"]
  assert get(db, path, [#("metrics", "no_such_metric")]).status == 400
  assert get(db, path, [#("from", "10"), #("to", "5")]).status == 400
  assert get(db, path, [#("step", "soon")]).status == 400
}

pub fn latest_is_the_newest_snapshot_or_not_found_test() {
  use db <- with_db
  assert get(db, ["observe", "vms", "vm-query-latest", "latest"], []).status
    == 404
  let assert Ok(Nil) =
    store.write(db, [
      #("vm-query-latest", snap(1, boot)),
      #("vm-query-latest", snap(2, boot)),
    ])
  let response = get(db, ["observe", "vms", "vm-query-latest", "latest"], [])
  assert response.status == 200
  assert snapshot.decode(response.body) == Ok(snap(2, boot))
}

pub fn the_newest_snapshots_come_oldest_first_with_the_newest_as_cursor_test() {
  use db <- with_db
  let assert Ok(Nil) =
    store.write(db, [
      #("vm-query-newest", snap(1, boot)),
      #("vm-query-newest", snap(2, boot)),
      #("vm-query-newest", snap(3, boot)),
      #("vm-query-newest", snap(4, boot)),
    ])
  let response =
    get(db, ["observe", "vms", "vm-query-newest", "snapshots"], [
      #("limit", "2"),
    ])
  assert response.status == 200
  assert seqs_at(response.body, "snapshots") == [3, 4]
  assert cursor_seq(response.body) == 4
}

pub fn a_poll_with_a_cursor_gets_only_what_is_new_test() {
  use db <- with_db
  let assert Ok(Nil) =
    store.write(db, [
      #("vm-query-poll", snap(1, boot)),
      #("vm-query-poll", snap(2, boot)),
      #("vm-query-poll", snap(3, boot)),
    ])
  let path = ["observe", "vms", "vm-query-poll", "snapshots"]
  let first = get(db, path, [#("boot", "1799999940000"), #("after", "1")])
  assert seqs_at(first.body, "snapshots") == [2, 3]
  assert cursor_seq(first.body) == 3
  // Caught up: nothing, and the cursor is still where the reader is.
  let again = get(db, path, [#("boot", "1799999940000"), #("after", "3")])
  assert seqs_at(again.body, "snapshots") == []
  assert cursor_seq(again.body) == 3
}

pub fn a_cursor_from_an_earlier_boot_gets_the_whole_later_boot_test() {
  use db <- with_db
  let boot_two = boot + 10_000
  let assert Ok(Nil) =
    store.write(db, [
      #("vm-query-restart", snap(1, boot)),
      #("vm-query-restart", snap(2, boot)),
      #("vm-query-restart", snap(1, boot_two)),
      #("vm-query-restart", snap(2, boot_two)),
    ])
  let response =
    get(db, ["observe", "vms", "vm-query-restart", "snapshots"], [
      #("boot", "1799999940000"),
      #("after", "2"),
    ])
  assert seqs_at(response.body, "snapshots") == [1, 2]
}

pub fn a_poll_refuses_a_cursor_that_is_not_a_number_test() {
  use db <- with_db
  let path = ["observe", "vms", "vm-query-cursor", "snapshots"]
  assert get(db, path, [#("boot", "x"), #("after", "1")]).status == 400
  assert get(db, path, [#("after", "1")]).status == 400
}

pub fn a_new_event_stream_starts_after_the_newest_snapshot_test() {
  use db <- with_db
  let assert Ok(Nil) =
    store.write(db, [
      #("vm-query-events", snap(1, boot)),
      #("vm-query-events", snap(2, boot)),
      #("vm-query-events", snap(3, boot)),
    ])
  assert query.events_start(db, "vm-query-events", Error(Nil)) == Ok(#(boot, 3))
}

pub fn an_event_stream_resumes_after_the_last_event_id_test() {
  use db <- with_db
  let assert Ok(Nil) =
    store.write(db, [
      #("vm-query-resume", snap(1, boot)),
      #("vm-query-resume", snap(2, boot)),
      #("vm-query-resume", snap(3, boot)),
    ])
  let assert Ok(cursor) =
    query.events_start(db, "vm-query-resume", Ok(int.to_string(boot) <> ".1"))
  assert cursor == #(boot, 1)
  let assert Ok(#(next, bodies)) =
    query.events_step(db, "vm-query-resume", cursor)
  assert list.map(bodies, fn(body) { body.seq }) == [2, 3]
  assert next == #(boot, 3)
  // Caught up: nothing, and the cursor does not move.
  let assert Ok(#(still, none)) = query.events_step(db, "vm-query-resume", next)
  assert none == []
  assert still == next
}

pub fn an_unreadable_event_id_is_treated_as_no_id_test() {
  use db <- with_db
  let assert Ok(Nil) = store.write(db, [#("vm-query-garbage", snap(1, boot))])
  assert query.events_start(db, "vm-query-garbage", Ok("not-an-id"))
    == Ok(#(boot, 1))
}

pub fn a_vm_with_no_history_starts_its_stream_at_zero_test() {
  use db <- with_db
  assert query.events_start(db, "vm-query-nothing", Error(Nil)) == Ok(#(0, 0))
}
