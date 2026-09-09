//// Minimal typed access for regions - just enough to give the nodes
//// tests a valid foreign key to point at. Full region management belongs
//// to a future infra task.

import control_plane/persistence/error.{type PersistenceError}
import control_plane/persistence/ids.{type RegionId, RegionId}
import control_plane/persistence/sql
import pog

pub type Region {
  Region(
    id: RegionId,
    name: String,
    provider: String,
    /// A small, stable per-region number (starts at 1) the WireGuard
    /// overlay mesh partitions its /16 into /24s with - see
    /// docs/wireguard-mesh.md and control_plane/wireguard.gleam.
    region_index: Int,
  )
}

pub fn create(
  db: pog.Connection,
  name: String,
  provider: String,
) -> Result(Region, PersistenceError) {
  case sql.create_region(db, name, provider) {
    Ok(pog.Returned(_, [row])) ->
      Ok(Region(RegionId(row.id), row.name, row.provider, row.region_index))
    Ok(_) -> Error(error.Other("expected exactly one row back from insert"))
    Error(err) -> Error(error.from_query_error(err))
  }
}

pub fn get_by_id(
  db: pog.Connection,
  id: RegionId,
) -> Result(Region, PersistenceError) {
  case sql.get_region_by_id(db, id.uuid) {
    Ok(pog.Returned(_, [row])) ->
      Ok(Region(RegionId(row.id), row.name, row.provider, row.region_index))
    Ok(pog.Returned(_, [])) -> Error(error.NotFound)
    Ok(_) -> Error(error.Other("expected at most one row"))
    Error(err) -> Error(error.from_query_error(err))
  }
}
