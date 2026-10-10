//// Typed CRUD for placements ("an app's desired state in one region" -
//// see `docs/data-model.md` §2.7), wrapping the squirrel-generated
//// queries in `sql.gleam` with opaque IDs and `PersistenceError`. The
//// `placements` table itself has existed since the initial migration;
//// this module is its first Gleam caller (`control_plane/deploy.gleam`).

import control_plane/persistence/error.{type PersistenceError}
import control_plane/persistence/ids.{
  type ApplicationId, type PlacementId, type RegionId, type ReleaseId,
  PlacementId,
}
import control_plane/persistence/sql
import pog

pub type Placement {
  Placement(
    id: PlacementId,
    app_id: ApplicationId,
    region_id: RegionId,
    desired_release_id: ReleaseId,
    desired_replica_count: Int,
  )
}

/// Creates an app's placement for a region, or updates its desired
/// state in place if one already exists - see `upsert_placement.sql`'s
/// own comment. A cold deploy calls this once per target region before
/// touching any `Instance` rows, so `desired_release_id`/
/// `desired_replica_count` always reflect the deploy currently in
/// flight even if provisioning the instances themselves fails partway
/// through.
pub fn upsert(
  db: pog.Connection,
  app_id: ApplicationId,
  region_id: RegionId,
  desired_release_id: ReleaseId,
  desired_replica_count: Int,
) -> Result(Placement, PersistenceError) {
  case
    sql.upsert_placement(
      db,
      app_id.uuid,
      region_id.uuid,
      desired_release_id.uuid,
      desired_replica_count,
    )
  {
    Ok(pog.Returned(_, [row])) -> Ok(from_upsert_row(row))
    Ok(_) -> Error(error.Other("expected exactly one row back from upsert"))
    Error(err) -> Error(error.from_query_error(err))
  }
}

pub fn get_for_app_region(
  db: pog.Connection,
  app_id: ApplicationId,
  region_id: RegionId,
) -> Result(Placement, PersistenceError) {
  case sql.get_placement_for_app_region(db, app_id.uuid, region_id.uuid) {
    Ok(pog.Returned(_, [row])) -> Ok(from_get_row(row))
    Ok(pog.Returned(_, [])) -> Error(error.NotFound)
    Ok(_) -> Error(error.Other("expected at most one row"))
    Error(err) -> Error(error.from_query_error(err))
  }
}

fn from_upsert_row(row: sql.UpsertPlacementRow) -> Placement {
  Placement(
    PlacementId(row.id),
    ids.ApplicationId(row.app_id),
    ids.RegionId(row.region_id),
    ids.ReleaseId(row.desired_release_id),
    row.desired_replica_count,
  )
}

pub fn get_by_id(
  db: pog.Connection,
  id: PlacementId,
) -> Result(Placement, PersistenceError) {
  case sql.get_placement_by_id(db, id.uuid) {
    Ok(pog.Returned(_, [row])) ->
      Ok(Placement(
        PlacementId(row.id),
        ids.ApplicationId(row.app_id),
        ids.RegionId(row.region_id),
        ids.ReleaseId(row.desired_release_id),
        row.desired_replica_count,
      ))
    Ok(pog.Returned(_, [])) -> Error(error.NotFound)
    Ok(_) -> Error(error.Other("expected at most one row"))
    Error(err) -> Error(error.from_query_error(err))
  }
}

fn from_get_row(row: sql.GetPlacementForAppRegionRow) -> Placement {
  Placement(
    PlacementId(row.id),
    ids.ApplicationId(row.app_id),
    ids.RegionId(row.region_id),
    ids.ReleaseId(row.desired_release_id),
    row.desired_replica_count,
  )
}
