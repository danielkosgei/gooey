//// Typed access to a hot-upgrade attempt's event log - every phase the
//// guest agent reported (`preflight_ok`, `suspended`, `installed`,
//// `migrated`, `health_failed`, `rollback_installed`, ...) in order, each
//// with its detail text. What a CLI or UI reads to show *what happened*
//// during an attempt, not just how it ended. `control_plane/hot_upgrade`
//// is the only writer.

import control_plane/persistence/error.{type PersistenceError}
import control_plane/persistence/ids.{type HotUpgradeAttemptId}
import control_plane/persistence/sql
import gleam/list
import gleam/string
import gleam/time/timestamp.{type Timestamp}
import pog

pub type Event {
  Event(
    attempt_id: HotUpgradeAttemptId,
    seq: Int,
    phase: String,
    detail: String,
    created_at: Timestamp,
  )
}

/// Appends one event. `seq` orders events within the attempt (1, 2, ...).
pub fn append(
  db: pog.Connection,
  attempt_id: HotUpgradeAttemptId,
  seq: Int,
  phase: String,
  detail: String,
) -> Result(Event, PersistenceError) {
  case sql.create_hot_upgrade_event(db, attempt_id.uuid, seq, phase, detail) {
    Ok(pog.Returned(_, [row])) ->
      Ok(Event(
        ids.HotUpgradeAttemptId(row.attempt_id),
        row.seq,
        row.phase,
        row.detail,
        row.created_at,
      ))
    Ok(_) -> Error(error.Other("expected exactly one row back from insert"))
    Error(err) -> Error(error.from_query_error(err))
  }
}

/// Splits a guest event line (`"<phase> <detail>"`, the text after the
/// wire protocol's `EVENT ` prefix) into its phase and detail.
pub fn parse_line(line: String) -> #(String, String) {
  case string.split_once(line, " ") {
    Ok(#(phase, detail)) -> #(phase, detail)
    Error(Nil) -> #(line, "")
  }
}

pub fn list_for_attempt(
  db: pog.Connection,
  attempt_id: HotUpgradeAttemptId,
) -> Result(List(Event), PersistenceError) {
  case sql.list_hot_upgrade_events_for_attempt(db, attempt_id.uuid) {
    Ok(pog.Returned(_, rows)) ->
      Ok(
        list.map(rows, fn(row) {
          Event(
            ids.HotUpgradeAttemptId(row.attempt_id),
            row.seq,
            row.phase,
            row.detail,
            row.created_at,
          )
        }),
      )
    Error(err) -> Error(error.from_query_error(err))
  }
}
