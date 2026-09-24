//// `hot_upgrade.advance_placement`: the placement's desired release only
//// moves to the upgraded release once no running instance is left on the
//// old one - so a restart or scale-up (which start instances at the
//// placement's desired release) never boots code older than what the
//// instances were upgraded to, and a partially failed hot deploy leaves
//// the placement where a retry will find the instances still to upgrade.

import control_plane/hot_upgrade
import control_plane/persistence/fixtures
import control_plane/persistence/instances
import control_plane/persistence/nodes
import control_plane/persistence/placements
import control_plane/persistence/releases
import control_plane/persistence/test_support.{with_db}
import pog

pub fn the_placement_moves_only_once_every_instance_is_upgraded_test() {
  use db <- with_db()
  let app = fixtures.application(db)
  let region = fixtures.region(db)
  let node = fixtures.node(db, region, "advance-placement@node", "cookie")
  let old_release = fixtures.release(db, app)
  let new_release = fixtures.release(db, app)
  let assert Ok(placement) =
    placements.upsert(db, app.id, region.id, old_release.id, 2)
  let first = running_instance(db, placement, node, old_release)
  let second = running_instance(db, placement, node, old_release)

  // One instance upgraded, one rolled back: the placement stays put.
  let assert Ok(_) = instances.update_release(db, first.id, new_release.id)
  let assert Ok(False) =
    hot_upgrade.advance_placement(db, placement, old_release.id, new_release.id)
  let assert Ok(unchanged) =
    placements.get_for_app_region(db, app.id, region.id)
  assert unchanged.desired_release_id == old_release.id

  // The retry upgrades the other one: now it moves, replica count kept.
  let assert Ok(_) = instances.update_release(db, second.id, new_release.id)
  let assert Ok(True) =
    hot_upgrade.advance_placement(db, placement, old_release.id, new_release.id)
  let assert Ok(advanced) = placements.get_for_app_region(db, app.id, region.id)
  assert advanced.desired_release_id == new_release.id
  assert advanced.desired_replica_count == 2
}

pub fn instances_that_are_not_running_do_not_hold_the_placement_back_test() {
  use db <- with_db()
  let app = fixtures.application(db)
  let region = fixtures.region(db)
  let node = fixtures.node(db, region, "advance-draining@node", "cookie")
  let old_release = fixtures.release(db, app)
  let new_release = fixtures.release(db, app)
  let assert Ok(placement) =
    placements.upsert(db, app.id, region.id, old_release.id, 1)
  let upgraded = running_instance(db, placement, node, old_release)
  let draining = running_instance(db, placement, node, old_release)
  let assert Ok(_) = instances.update_release(db, upgraded.id, new_release.id)
  let assert Ok(_) =
    instances.update_status(db, draining.id, instances.Draining)

  let assert Ok(True) =
    hot_upgrade.advance_placement(db, placement, old_release.id, new_release.id)
  Nil
}

fn running_instance(
  db: pog.Connection,
  placement: placements.Placement,
  node: nodes.Node,
  release: releases.Release,
) -> instances.Instance {
  let assert Ok(instance) =
    instances.create(db, placement.id, node.id, release.id)
  let assert Ok(running) =
    instances.update_status(db, instance.id, instances.Running)
  running
}
