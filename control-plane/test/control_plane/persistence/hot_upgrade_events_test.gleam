import control_plane/persistence/fixtures
import control_plane/persistence/hot_upgrade_attempts
import control_plane/persistence/hot_upgrade_events
import control_plane/persistence/instances
import control_plane/persistence/placements
import control_plane/persistence/test_support.{with_db}
import gleam/list
import gleam/option.{Some}

pub fn a_rolled_back_attempt_keeps_its_ordered_event_log_test() {
  use db <- with_db()

  let app = fixtures.application(db)
  let region = fixtures.region(db)
  let release = fixtures.release(db, app)
  let node = fixtures.node(db, region, "hot-upgrade-events@node", "cookie")
  let assert Ok(placement) =
    placements.upsert(db, app.id, region.id, release.id, 1)
  let assert Ok(instance) =
    instances.create(db, placement.id, node.id, release.id)
  let assert Ok(attempt) =
    hot_upgrade_attempts.create(db, instance.id, release.id, release.id)

  let assert Ok(_) =
    hot_upgrade_events.append(db, attempt.id, 2, "health_failed", "lost=3")
  let assert Ok(_) =
    hot_upgrade_events.append(db, attempt.id, 1, "installed", "ms=6")
  let assert Ok(_) =
    hot_upgrade_events.append(db, attempt.id, 3, "rolled_back", "")

  let assert Ok(rolled_back) =
    hot_upgrade_attempts.update_status(
      db,
      attempt.id,
      hot_upgrade_attempts.RolledBack,
      Some("health gate failed"),
    )
  assert rolled_back.status == hot_upgrade_attempts.RolledBack

  let assert Ok(events) = hot_upgrade_events.list_for_attempt(db, attempt.id)
  assert list.map(events, fn(event) { #(event.seq, event.phase, event.detail) })
    == [
      #(1, "installed", "ms=6"),
      #(2, "health_failed", "lost=3"),
      #(3, "rolled_back", ""),
    ]
}

pub fn parse_line_splits_phase_from_detail_test() {
  assert hot_upgrade_events.parse_line("installed ms=6")
    == #("installed", "ms=6")
  assert hot_upgrade_events.parse_line("permanent") == #("permanent", "")
  assert hot_upgrade_events.parse_line("connections before=500 after=500")
    == #("connections", "before=500 after=500")
}
