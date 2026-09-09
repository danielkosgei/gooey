//// Minimal typed access for applications - just enough to give the
//// releases/nodes tests a valid foreign key to point at. Full
//// application CRUD (and parsing `gleam.toml`) belongs to the ingestion
//// task.

import control_plane/persistence/error.{type PersistenceError}
import control_plane/persistence/ids.{
  type ApplicationId, type ProjectId, ApplicationId,
}
import control_plane/persistence/sql
import gleam/time/timestamp.{type Timestamp}
import pog

pub type Application {
  Application(
    id: ApplicationId,
    project_id: ProjectId,
    name: String,
    source_repo_url: String,
    source_subdirectory: String,
    created_at: Timestamp,
  )
}

pub fn create(
  db: pog.Connection,
  project_id: ProjectId,
  name: String,
  source_repo_url: String,
  source_subdirectory: String,
) -> Result(Application, PersistenceError) {
  case
    sql.create_application(
      db,
      project_id.uuid,
      name,
      source_repo_url,
      source_subdirectory,
    )
  {
    Ok(pog.Returned(_, [row])) ->
      Ok(Application(
        ApplicationId(row.id),
        ids.ProjectId(row.project_id),
        row.name,
        row.source_repo_url,
        row.source_subdirectory,
        row.created_at,
      ))
    Ok(_) -> Error(error.Other("expected exactly one row back from insert"))
    Error(err) -> Error(error.from_query_error(err))
  }
}

pub fn get_by_id(
  db: pog.Connection,
  id: ApplicationId,
) -> Result(Application, PersistenceError) {
  case sql.get_application_by_id(db, id.uuid) {
    Ok(pog.Returned(_, [row])) ->
      Ok(Application(
        ApplicationId(row.id),
        ids.ProjectId(row.project_id),
        row.name,
        row.source_repo_url,
        row.source_subdirectory,
        row.created_at,
      ))
    Ok(pog.Returned(_, [])) -> Error(error.NotFound)
    Ok(_) -> Error(error.Other("expected at most one row"))
    Error(err) -> Error(error.from_query_error(err))
  }
}
