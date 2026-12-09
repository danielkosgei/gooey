//// The query API over the runtime-health store: what the web UI polls, and
//// what its event stream is built from. Pure request handling - the HTTP
//// listener (`observe/http`) passes it the path, the query string and the
//// clock, and gets back a status and a JSON body. docs/observe-storage.md
//// has the design and the response shapes.
////
//// Routes, all `GET`:
////
//// * `/observe/vms` - the fleet: each VM's newest sample, for every VM that
////   has sampled in the last `window_ms` (default 5 minutes).
//// * `/observe/vms/:vm/series` - one VM's samples bucketed over
////   `from`..`to` (unix ms; default the last hour). `step` (ms) sets the
////   bucket width (default so there are about 240 buckets, rounded up to whole
////   minutes, ten minutes or hours once it is that long; never less than
////   1000 ms, never more than 1000 buckets); `metrics` picks some by name. A
////   step of whole minutes is served from rollups, so it stays fast over days.
//// * `/observe/vms/:vm/latest` - the newest snapshot, whole.
//// * `/observe/vms/:vm/snapshots` - without `boot` and `after`, the `limit`
////   newest snapshots (default 10). With them, the snapshots after the cursor
////   `(boot, after)`, oldest first (default 50): the way a poller stays
////   current, keeping the `cursor` each reply gives it.
//// * `/observe/vms/:vm/events` - a server-sent event stream of new snapshots.
////   The HTTP layer runs it; `events_start` and `events_step` are its
////   cursor, so the two cannot disagree about what is new.
////
//// Every reply is JSON. Errors are `{"error": "..."}` with a 4xx or 503 status.

import control_plane/observe/store.{type Body, type Bucket, type Sample}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import pog

/// What the HTTP layer sends back.
pub type Response {
  Response(status: Int, body: String)
}

/// A position in one VM's history: `(boot_ms, seq)`. Snapshots after it are
/// the ones not yet seen.
pub type Cursor =
  #(Int, Int)

/// The default and the most a series may span: samples are kept no longer
/// than retention, so a wider window would come back empty.
const default_span_ms = 3_600_000

const max_buckets = 1000

const target_buckets = 240

const min_step_ms = 1000

const default_window_ms = 300_000

const default_snapshot_limit = 10

const max_snapshot_limit = 100

const default_poll_limit = 50

const max_poll_limit = 200

pub fn handle(
  db: pog.Connection,
  method: String,
  path: List(String),
  query: List(#(String, String)),
  now_ms: Int,
) -> Response {
  case method {
    "GET" ->
      case path {
        ["observe", "vms"] -> fleet(db, query, now_ms)
        ["observe", "vms", vm_id, "series"] ->
          with_vm(vm_id, fn() { series(db, vm_id, query, now_ms) })
        ["observe", "vms", vm_id, "latest"] ->
          with_vm(vm_id, fn() { latest(db, vm_id) })
        ["observe", "vms", vm_id, "snapshots"] ->
          with_vm(vm_id, fn() { snapshots(db, vm_id, query) })
        _ -> error(404, "no such route")
      }
    _ -> error(405, "only GET is supported")
  }
}

/// Whether a path segment can be a VM id: what instance ids are made of.
pub fn valid_vm_id(vm_id: String) -> Bool {
  let length = string.length(vm_id)
  length > 0
  && length <= 64
  && list.all(string.to_graphemes(vm_id), fn(char) {
    case char {
      "-" | "_" -> True
      _ -> is_alphanumeric(char)
    }
  })
}

/// Where an event stream starts: after the `Last-Event-ID` the client sent
/// (`boot.seq`, as the stream numbers its events), or else after the newest
/// snapshot, so a new subscriber gets what happens next rather than the whole
/// history. A missing or unreadable id is treated as no id.
pub fn events_start(
  db: pog.Connection,
  vm_id: String,
  last_event_id: Result(String, Nil),
) -> Result(Cursor, Nil) {
  case parse_cursor(last_event_id) {
    Ok(cursor) -> Ok(cursor)
    Error(Nil) ->
      case store.newest(db, vm_id, 1) {
        Ok([newest]) -> Ok(#(newest.boot_ms, newest.seq))
        Ok(_) -> Ok(#(0, 0))
        Error(_) -> Error(Nil)
      }
  }
}

/// The snapshots after `cursor`, oldest first, and the cursor to continue
/// from (the last of them, or `cursor` itself if there are none).
pub fn events_step(
  db: pog.Connection,
  vm_id: String,
  cursor: Cursor,
) -> Result(#(Cursor, List(Body)), Nil) {
  case store.after(db, vm_id, cursor.0, cursor.1, max_poll_limit) {
    Ok(bodies) -> Ok(#(advance(cursor, bodies), bodies))
    Error(_) -> Error(Nil)
  }
}

fn fleet(
  db: pog.Connection,
  query: List(#(String, String)),
  now_ms: Int,
) -> Response {
  case
    int_param(
      query,
      "window_ms",
      default_window_ms,
      1000,
      store.samples_retention_ms,
    )
  {
    Error(Nil) ->
      error(400, "window_ms must be a number of ms, 1000 to 604800000")
    Ok(window_ms) ->
      case store.fleet(db, now_ms - window_ms) {
        Ok(samples) ->
          ok(
            json.object([
              #("window_ms", json.int(window_ms)),
              #("vms", json.array(samples, sample_json)),
            ]),
          )
        Error(_) -> unavailable()
      }
  }
}

fn series(
  db: pog.Connection,
  vm_id: String,
  query: List(#(String, String)),
  now_ms: Int,
) -> Response {
  let earliest = now_ms - store.samples_retention_ms
  let to_ms = int_param(query, "to", now_ms, 0, now_ms + 1)
  let from_ms =
    int_param(query, "from", now_ms - default_span_ms, 0, now_ms + 1)
  case to_ms, from_ms, metric_selection(query) {
    Ok(to_ms), Ok(from_ms), Ok(metrics) -> {
      let from_ms = int.max(from_ms, earliest)
      case to_ms > from_ms {
        False -> error(400, "from must be before to")
        True -> {
          let span = to_ms - from_ms
          let fitting =
            round_step(int.max(min_step_ms, ceiling_div(span, target_buckets)))
          let at_least = ceiling_div(span, max_buckets)
          case int_param(query, "step", fitting, 1, span) {
            Error(Nil) -> error(400, "step must be a number of ms")
            Ok(requested) -> {
              let step_ms = int.max(requested, int.max(min_step_ms, at_least))
              case store.series(db, vm_id, from_ms, to_ms, step_ms) {
                Ok(buckets) ->
                  ok(
                    json.object([
                      #("vm_id", json.string(vm_id)),
                      #("from_ms", json.int(from_ms)),
                      #("to_ms", json.int(to_ms)),
                      #("step_ms", json.int(step_ms)),
                      #("buckets", json.array(buckets, bucket_json(_, metrics))),
                    ]),
                  )
                Error(_) -> unavailable()
              }
            }
          }
        }
      }
    }
    _, _, _ ->
      error(
        400,
        "from and to must be numbers of unix ms; metrics must name known metrics",
      )
  }
}

/// Rounds a default step up to whole multiples of the longest rollup period
/// it is at least as long as (an hour, ten minutes, a minute): its buckets
/// then fall on round times, and the store serves it from those rollups
/// (`store.series`), reading at most a few thousand rows however long the
/// window.
fn round_step(step_ms: Int) -> Int {
  case list.find(store.rollup_periods_ms, fn(period) { step_ms >= period }) {
    Ok(period) -> ceiling_div(step_ms, period) * period
    Error(Nil) -> step_ms
  }
}

fn latest(db: pog.Connection, vm_id: String) -> Response {
  case store.latest_body(db, vm_id) {
    Ok(Some(body)) -> Response(200, body)
    Ok(None) -> error(404, "no snapshot for this VM")
    Error(_) -> unavailable()
  }
}

fn snapshots(
  db: pog.Connection,
  vm_id: String,
  query: List(#(String, String)),
) -> Response {
  case list.key_find(query, "after") {
    Error(Nil) ->
      case
        int_param(query, "limit", default_snapshot_limit, 1, max_snapshot_limit)
      {
        Error(Nil) -> error(400, "limit must be 1 to 100")
        Ok(limit) ->
          case store.newest(db, vm_id, limit) {
            Ok(newest_first) ->
              snapshots_reply(vm_id, None, list.reverse(newest_first))
            Error(_) -> unavailable()
          }
      }
    Ok(_) ->
      case parse_cursor(cursor_from_query(query)) {
        Error(Nil) -> error(400, "after and boot must be numbers")
        Ok(cursor) ->
          case
            int_param(query, "limit", default_poll_limit, 1, max_poll_limit)
          {
            Error(Nil) -> error(400, "limit must be 1 to 200")
            Ok(limit) ->
              case store.after(db, vm_id, cursor.0, cursor.1, limit) {
                Ok(bodies) ->
                  snapshots_reply(vm_id, Some(advance(cursor, bodies)), bodies)
                Error(_) -> unavailable()
              }
          }
      }
  }
}

/// `cursor` is where the reader is now. With no `cursor` (the newest-N form)
/// it is the last snapshot returned, or null.
fn snapshots_reply(
  vm_id: String,
  cursor: Option(Cursor),
  bodies: List(Body),
) -> Response {
  let cursor_json = case cursor {
    None ->
      case list.last(bodies) {
        Ok(last) -> cursor_json(#(last.boot_ms, last.seq))
        Error(Nil) -> "null"
      }
    Some(cursor) -> cursor_json(cursor)
  }
  let snapshot_texts = list.map(bodies, fn(body) { body.body })
  Response(
    200,
    "{\"vm_id\":"
      <> json.to_string(json.string(vm_id))
      <> ",\"cursor\":"
      <> cursor_json
      <> ",\"snapshots\":["
      <> string.join(snapshot_texts, ",")
      <> "]}",
  )
}

fn with_vm(vm_id: String, then: fn() -> Response) -> Response {
  case valid_vm_id(vm_id) {
    True -> then()
    False -> error(400, "not a VM id")
  }
}

fn sample_json(sample: Sample) -> json.Json {
  json.object([
    #("vm_id", json.string(sample.vm_id)),
    #("boot_ms", json.int(sample.boot_ms)),
    #("seq", json.int(sample.seq)),
    #("taken_at_ms", json.int(sample.taken_at_ms)),
    #(
      "metrics",
      json.object(
        list.map(sample.metrics, fn(metric) {
          #(metric.0, json.nullable(metric.1, json.int))
        }),
      ),
    ),
  ])
}

fn bucket_json(bucket: Bucket, metrics: List(String)) -> json.Json {
  json.object([
    #("at_ms", json.int(bucket.at_ms)),
    #("samples", json.int(bucket.samples)),
    #(
      "metrics",
      json.object(
        bucket.stats
        |> list.filter(fn(entry) { list.contains(metrics, entry.0) })
        |> list.map(fn(entry) {
          let #(name, stat) = entry
          #(
            name,
            json.object([
              #("avg", json.nullable(stat.avg, json.float)),
              #("max", json.nullable(stat.max, json.int)),
            ]),
          )
        }),
      ),
    ),
  ])
}

/// `metrics=a,b` (or all of them, when absent), each a known metric name.
fn metric_selection(
  query: List(#(String, String)),
) -> Result(List(String), Nil) {
  case list.key_find(query, "metrics") {
    Error(Nil) -> Ok(store.metric_names)
    Ok(raw) -> {
      let names =
        raw
        |> string.split(",")
        |> list.filter(fn(name) { name != "" })
      case names, list.all(names, list.contains(store.metric_names, _)) {
        [], _ -> Error(Nil)
        _, True -> Ok(names)
        _, False -> Error(Nil)
      }
    }
  }
}

/// An integer parameter, `default` when absent, and an error unless it is
/// within `[min, max]`.
fn int_param(
  query: List(#(String, String)),
  key: String,
  default: Int,
  min: Int,
  max: Int,
) -> Result(Int, Nil) {
  case list.key_find(query, key) {
    Error(Nil) -> Ok(default)
    Ok(raw) ->
      case int.parse(raw) {
        Ok(value) if value >= min && value <= max -> Ok(value)
        _ -> Error(Nil)
      }
  }
}

fn cursor_from_query(query: List(#(String, String))) -> Result(String, Nil) {
  case list.key_find(query, "boot"), list.key_find(query, "after") {
    Ok(boot), Ok(after) -> Ok(boot <> "." <> after)
    _, _ -> Error(Nil)
  }
}

/// Reads `boot.seq`, the form the event stream numbers its events with.
fn parse_cursor(raw: Result(String, Nil)) -> Result(Cursor, Nil) {
  case raw {
    Error(Nil) -> Error(Nil)
    Ok(text) ->
      case string.split(text, ".") {
        [boot, seq] ->
          case int.parse(boot), int.parse(seq) {
            Ok(boot), Ok(seq) if boot >= 0 && seq >= 0 -> Ok(#(boot, seq))
            _, _ -> Error(Nil)
          }
        _ -> Error(Nil)
      }
  }
}

/// The cursor after reading `bodies`: the last one's, or `cursor` if none.
fn advance(cursor: Cursor, bodies: List(Body)) -> Cursor {
  case list.last(bodies) {
    Ok(last) -> #(last.boot_ms, last.seq)
    Error(Nil) -> cursor
  }
}

fn cursor_json(cursor: Cursor) -> String {
  json.to_string(
    json.object([
      #("boot_ms", json.int(cursor.0)),
      #("seq", json.int(cursor.1)),
    ]),
  )
}

fn ceiling_div(value: Int, by: Int) -> Int {
  { value + by - 1 } / by
}

fn is_alphanumeric(char: String) -> Bool {
  case string.to_utf_codepoints(char) {
    [codepoint] -> {
      let code = string.utf_codepoint_to_int(codepoint)
      { code >= 48 && code <= 57 }
      || { code >= 65 && code <= 90 }
      || { code >= 97 && code <= 122 }
    }
    _ -> False
  }
}

fn ok(body: json.Json) -> Response {
  Response(200, json.to_string(body))
}

fn error(status: Int, message: String) -> Response {
  Response(
    status,
    json.to_string(json.object([#("error", json.string(message))])),
  )
}

fn unavailable() -> Response {
  error(503, "the observability store is unavailable; try again")
}
