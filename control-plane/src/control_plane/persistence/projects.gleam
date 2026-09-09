//// Typed CRUD for projects, wrapping the squirrel-generated queries in
//// `sql.gleam` with opaque IDs and `PersistenceError`.

import control_plane/persistence/error.{type PersistenceError}
import control_plane/persistence/ids.{type OrgId, type ProjectId, ProjectId}
import control_plane/persistence/sql
import gleam/list
import gleam/time/timestamp.{type Timestamp}
import pog

pub type Project {
  Project(id: ProjectId, org_id: OrgId, name: String, created_at: Timestamp)
}

pub fn create(
  db: pog.Connection,
  org_id: OrgId,
  name: String,
) -> Result(Project, PersistenceError) {
  case sql.create_project(db, org_id.uuid, name) {
    Ok(pog.Returned(_, [row])) ->
      Ok(Project(
        ProjectId(row.id),
        ids.OrgId(row.org_id),
        row.name,
        row.created_at,
      ))
    Ok(_) -> Error(error.Other("expected exactly one row back from insert"))
    Error(err) -> Error(error.from_query_error(err))
  }
}

pub fn get_by_id(
  db: pog.Connection,
  id: ProjectId,
) -> Result(Project, PersistenceError) {
  case sql.get_project_by_id(db, id.uuid) {
    Ok(pog.Returned(_, [row])) ->
      Ok(Project(
        ProjectId(row.id),
        ids.OrgId(row.org_id),
        row.name,
        row.created_at,
      ))
    Ok(pog.Returned(_, [])) -> Error(error.NotFound)
    Ok(_) -> Error(error.Other("expected at most one row"))
    Error(err) -> Error(error.from_query_error(err))
  }
}

pub fn list_for_org(
  db: pog.Connection,
  org_id: OrgId,
) -> Result(List(Project), PersistenceError) {
  case sql.list_projects_for_org(db, org_id.uuid) {
    Ok(pog.Returned(_, rows)) ->
      Ok(
        list.map(rows, fn(row) {
          Project(
            ProjectId(row.id),
            ids.OrgId(row.org_id),
            row.name,
            row.created_at,
          )
        }),
      )
    Error(err) -> Error(error.from_query_error(err))
  }
}

pub fn rename(
  db: pog.Connection,
  id: ProjectId,
  new_name: String,
) -> Result(Project, PersistenceError) {
  case sql.rename_project(db, id.uuid, new_name) {
    Ok(pog.Returned(_, [row])) ->
      Ok(Project(
        ProjectId(row.id),
        ids.OrgId(row.org_id),
        row.name,
        row.created_at,
      ))
    Ok(pog.Returned(_, [])) -> Error(error.NotFound)
    Ok(_) -> Error(error.Other("expected at most one row"))
    Error(err) -> Error(error.from_query_error(err))
  }
}
