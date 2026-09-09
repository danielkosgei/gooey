//// Typed CRUD for organizations, wrapping the squirrel-generated queries
//// in `sql.gleam` with the opaque `OrgId` type and `PersistenceError`
//// instead of raw `Uuid`s and `pog.QueryError`.

import control_plane/persistence/error.{type PersistenceError}
import control_plane/persistence/ids.{type OrgId, OrgId}
import control_plane/persistence/sql
import gleam/list
import gleam/time/timestamp.{type Timestamp}
import pog
import youid/uuid.{type Uuid}

pub type Organization {
  Organization(
    id: OrgId,
    name: String,
    owner_user_id: Uuid,
    created_at: Timestamp,
  )
}

pub fn create(
  db: pog.Connection,
  name: String,
  owner_user_id: Uuid,
) -> Result(Organization, PersistenceError) {
  case sql.create_organization(db, name, owner_user_id) {
    Ok(pog.Returned(_, [row])) ->
      Ok(Organization(
        OrgId(row.id),
        row.name,
        row.owner_user_id,
        row.created_at,
      ))
    Ok(_) -> Error(error.Other("expected exactly one row back from insert"))
    Error(err) -> Error(error.from_query_error(err))
  }
}

pub fn get_by_id(
  db: pog.Connection,
  id: OrgId,
) -> Result(Organization, PersistenceError) {
  case sql.get_organization_by_id(db, id.uuid) {
    Ok(pog.Returned(_, [row])) ->
      Ok(Organization(
        OrgId(row.id),
        row.name,
        row.owner_user_id,
        row.created_at,
      ))
    Ok(pog.Returned(_, [])) -> Error(error.NotFound)
    Ok(_) -> Error(error.Other("expected at most one row"))
    Error(err) -> Error(error.from_query_error(err))
  }
}

pub fn list(
  db: pog.Connection,
) -> Result(List(Organization), PersistenceError) {
  case sql.list_organizations(db) {
    Ok(pog.Returned(_, rows)) ->
      Ok(
        list.map(rows, fn(row) {
          Organization(
            OrgId(row.id),
            row.name,
            row.owner_user_id,
            row.created_at,
          )
        }),
      )
    Error(err) -> Error(error.from_query_error(err))
  }
}

pub fn rename(
  db: pog.Connection,
  id: OrgId,
  new_name: String,
) -> Result(Organization, PersistenceError) {
  case sql.rename_organization(db, id.uuid, new_name) {
    Ok(pog.Returned(_, [row])) ->
      Ok(Organization(
        OrgId(row.id),
        row.name,
        row.owner_user_id,
        row.created_at,
      ))
    Ok(pog.Returned(_, [])) -> Error(error.NotFound)
    Ok(_) -> Error(error.Other("expected at most one row"))
    Error(err) -> Error(error.from_query_error(err))
  }
}
