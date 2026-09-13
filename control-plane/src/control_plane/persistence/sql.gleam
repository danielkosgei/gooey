//// This module contains the code to run the sql queries defined in
//// `./src/control_plane/persistence/sql`.
//// > 🐿️ This module was generated automatically using v4.7.0 of
//// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
////

import gleam/dynamic/decode
import gleam/option.{type Option}
import gleam/time/timestamp.{type Timestamp}
import pog
import youid/uuid.{type Uuid}

/// A row you get from running the `complete_release_build` query
/// defined in `./src/control_plane/persistence/sql/complete_release_build.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type CompleteReleaseBuildRow {
  CompleteReleaseBuildRow(
    id: Uuid,
    app_id: Uuid,
    version: Int,
    artifact_ref: String,
    strategy: ReleaseStrategy,
    status: ReleaseStatus,
    previous_release_id: Option(Uuid),
    created_by: Uuid,
    created_at: Timestamp,
    build_log_ref: Option(String),
  )
}

/// Record the outcome of a build for a release created with a
/// placeholder artifact_ref (see releases.gleam's create_pending):
/// the real, content-hash-derived artifact_ref on success, or a
/// storage location for the compile logs either way, plus the final
/// status (built/failed).
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn complete_release_build(
  db: pog.Connection,
  id: Uuid,
  arg_2: String,
  arg_3: ReleaseStatus,
  build_log_ref: String,
) -> Result(pog.Returned(CompleteReleaseBuildRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, uuid_decoder())
    use app_id <- decode.field(1, uuid_decoder())
    use version <- decode.field(2, decode.int)
    use artifact_ref <- decode.field(3, decode.string)
    use strategy <- decode.field(4, release_strategy_decoder())
    use status <- decode.field(5, release_status_decoder())
    use previous_release_id <- decode.field(6, decode.optional(uuid_decoder()))
    use created_by <- decode.field(7, uuid_decoder())
    use created_at <- decode.field(8, pog.timestamp_decoder())
    use build_log_ref <- decode.field(9, decode.optional(decode.string))
    decode.success(CompleteReleaseBuildRow(
      id:,
      app_id:,
      version:,
      artifact_ref:,
      strategy:,
      status:,
      previous_release_id:,
      created_by:,
      created_at:,
      build_log_ref:,
    ))
  }

  "-- Record the outcome of a build for a release created with a
-- placeholder artifact_ref (see releases.gleam's create_pending):
-- the real, content-hash-derived artifact_ref on success, or a
-- storage location for the compile logs either way, plus the final
-- status (built/failed).
update releases
set artifact_ref = $2, status = $3, build_log_ref = $4
where id = $1
returning id, app_id, version, artifact_ref, strategy, status, previous_release_id, created_by, created_at, build_log_ref;
"
  |> pog.query
  |> pog.parameter(pog.text(uuid.to_string(id)))
  |> pog.parameter(pog.text(arg_2))
  |> pog.parameter(release_status_encoder(arg_3))
  |> pog.parameter(pog.text(build_log_ref))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `create_application` query
/// defined in `./src/control_plane/persistence/sql/create_application.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type CreateApplicationRow {
  CreateApplicationRow(
    id: Uuid,
    project_id: Uuid,
    name: String,
    source_repo_url: String,
    source_subdirectory: String,
    created_at: Timestamp,
  )
}

/// Create an application inside a project and return the full row.
/// Supporting query: applications exist so releases/nodes tests have a
/// valid foreign key to point at; full application CRUD belongs to the
/// ingestion task.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn create_application(
  db: pog.Connection,
  arg_1: Uuid,
  arg_2: String,
  arg_3: String,
  arg_4: String,
) -> Result(pog.Returned(CreateApplicationRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, uuid_decoder())
    use project_id <- decode.field(1, uuid_decoder())
    use name <- decode.field(2, decode.string)
    use source_repo_url <- decode.field(3, decode.string)
    use source_subdirectory <- decode.field(4, decode.string)
    use created_at <- decode.field(5, pog.timestamp_decoder())
    decode.success(CreateApplicationRow(
      id:,
      project_id:,
      name:,
      source_repo_url:,
      source_subdirectory:,
      created_at:,
    ))
  }

  "-- Create an application inside a project and return the full row.
-- Supporting query: applications exist so releases/nodes tests have a
-- valid foreign key to point at; full application CRUD belongs to the
-- ingestion task.
insert into applications (project_id, name, source_repo_url, source_subdirectory)
values ($1, $2, $3, $4)
returning id, project_id, name, source_repo_url, source_subdirectory, created_at;
"
  |> pog.query
  |> pog.parameter(pog.text(uuid.to_string(arg_1)))
  |> pog.parameter(pog.text(arg_2))
  |> pog.parameter(pog.text(arg_3))
  |> pog.parameter(pog.text(arg_4))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `create_first_release` query
/// defined in `./src/control_plane/persistence/sql/create_first_release.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type CreateFirstReleaseRow {
  CreateFirstReleaseRow(
    id: Uuid,
    app_id: Uuid,
    version: Int,
    artifact_ref: String,
    strategy: ReleaseStrategy,
    status: ReleaseStatus,
    previous_release_id: Option(Uuid),
    created_by: Uuid,
    created_at: Timestamp,
    build_log_ref: Option(String),
  )
}

/// Create an application's first release (no predecessor). A separate
/// query from create_release.sql because Postgres doesn't expose parameter
/// nullability to squirrel, so a nullable previous_release_id can't be a
/// plain query parameter - see squirrel's README FAQ on nullable params.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn create_first_release(
  db: pog.Connection,
  arg_1: Uuid,
  arg_2: Int,
  arg_3: String,
  arg_4: ReleaseStrategy,
  arg_5: Uuid,
) -> Result(pog.Returned(CreateFirstReleaseRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, uuid_decoder())
    use app_id <- decode.field(1, uuid_decoder())
    use version <- decode.field(2, decode.int)
    use artifact_ref <- decode.field(3, decode.string)
    use strategy <- decode.field(4, release_strategy_decoder())
    use status <- decode.field(5, release_status_decoder())
    use previous_release_id <- decode.field(6, decode.optional(uuid_decoder()))
    use created_by <- decode.field(7, uuid_decoder())
    use created_at <- decode.field(8, pog.timestamp_decoder())
    use build_log_ref <- decode.field(9, decode.optional(decode.string))
    decode.success(CreateFirstReleaseRow(
      id:,
      app_id:,
      version:,
      artifact_ref:,
      strategy:,
      status:,
      previous_release_id:,
      created_by:,
      created_at:,
      build_log_ref:,
    ))
  }

  "-- Create an application's first release (no predecessor). A separate
-- query from create_release.sql because Postgres doesn't expose parameter
-- nullability to squirrel, so a nullable previous_release_id can't be a
-- plain query parameter - see squirrel's README FAQ on nullable params.
insert into releases (app_id, version, artifact_ref, strategy, created_by)
values ($1, $2, $3, $4, $5)
returning id, app_id, version, artifact_ref, strategy, status, previous_release_id, created_by, created_at, build_log_ref;
"
  |> pog.query
  |> pog.parameter(pog.text(uuid.to_string(arg_1)))
  |> pog.parameter(pog.int(arg_2))
  |> pog.parameter(pog.text(arg_3))
  |> pog.parameter(release_strategy_encoder(arg_4))
  |> pog.parameter(pog.text(uuid.to_string(arg_5)))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `create_node` query
/// defined in `./src/control_plane/persistence/sql/create_node.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type CreateNodeRow {
  CreateNodeRow(
    id: Uuid,
    region_id: Uuid,
    hostname: String,
    erlang_node_name: String,
    mesh_public_key: String,
    mesh_ip: String,
    agent_version: String,
    cpu_millicores: Int,
    memory_mb: Int,
    health_status: NodeHealthStatus,
    last_heartbeat_at: Option(Timestamp),
    decommissioned_at: Option(Timestamp),
    created_at: Timestamp,
    dist_cookie: String,
    wg_listen_port: Int,
  )
}

/// Register a node and return the full row. `id` and `mesh_ip` are
/// supplied by the caller rather than defaulted in SQL: the overlay IP is
/// deterministically derived from the node's id and its region's
/// region_index (see control_plane/wireguard.gleam), so the id has to be
/// chosen before the row exists in order to compute it.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn create_node(
  db: pog.Connection,
  arg_1: Uuid,
  arg_2: Uuid,
  arg_3: String,
  arg_4: String,
  arg_5: String,
  arg_6: String,
  arg_7: String,
  arg_8: Int,
  arg_9: Int,
  arg_10: String,
  arg_11: Int,
) -> Result(pog.Returned(CreateNodeRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, uuid_decoder())
    use region_id <- decode.field(1, uuid_decoder())
    use hostname <- decode.field(2, decode.string)
    use erlang_node_name <- decode.field(3, decode.string)
    use mesh_public_key <- decode.field(4, decode.string)
    use mesh_ip <- decode.field(5, decode.string)
    use agent_version <- decode.field(6, decode.string)
    use cpu_millicores <- decode.field(7, decode.int)
    use memory_mb <- decode.field(8, decode.int)
    use health_status <- decode.field(9, node_health_status_decoder())
    use last_heartbeat_at <- decode.field(
      10,
      decode.optional(pog.timestamp_decoder()),
    )
    use decommissioned_at <- decode.field(
      11,
      decode.optional(pog.timestamp_decoder()),
    )
    use created_at <- decode.field(12, pog.timestamp_decoder())
    use dist_cookie <- decode.field(13, decode.string)
    use wg_listen_port <- decode.field(14, decode.int)
    decode.success(CreateNodeRow(
      id:,
      region_id:,
      hostname:,
      erlang_node_name:,
      mesh_public_key:,
      mesh_ip:,
      agent_version:,
      cpu_millicores:,
      memory_mb:,
      health_status:,
      last_heartbeat_at:,
      decommissioned_at:,
      created_at:,
      dist_cookie:,
      wg_listen_port:,
    ))
  }

  "-- Register a node and return the full row. `id` and `mesh_ip` are
-- supplied by the caller rather than defaulted in SQL: the overlay IP is
-- deterministically derived from the node's id and its region's
-- region_index (see control_plane/wireguard.gleam), so the id has to be
-- chosen before the row exists in order to compute it.
insert into nodes (id, region_id, hostname, erlang_node_name, mesh_public_key, mesh_ip, agent_version, cpu_millicores, memory_mb, dist_cookie, wg_listen_port)
values ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11)
returning id, region_id, hostname, erlang_node_name, mesh_public_key, mesh_ip, agent_version, cpu_millicores, memory_mb, health_status, last_heartbeat_at, decommissioned_at, created_at, dist_cookie, wg_listen_port;
"
  |> pog.query
  |> pog.parameter(pog.text(uuid.to_string(arg_1)))
  |> pog.parameter(pog.text(uuid.to_string(arg_2)))
  |> pog.parameter(pog.text(arg_3))
  |> pog.parameter(pog.text(arg_4))
  |> pog.parameter(pog.text(arg_5))
  |> pog.parameter(pog.text(arg_6))
  |> pog.parameter(pog.text(arg_7))
  |> pog.parameter(pog.int(arg_8))
  |> pog.parameter(pog.int(arg_9))
  |> pog.parameter(pog.text(arg_10))
  |> pog.parameter(pog.int(arg_11))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `create_organization` query
/// defined in `./src/control_plane/persistence/sql/create_organization.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type CreateOrganizationRow {
  CreateOrganizationRow(
    id: Uuid,
    name: String,
    owner_user_id: Uuid,
    created_at: Timestamp,
  )
}

/// Create an organization and return the full row.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn create_organization(
  db: pog.Connection,
  arg_1: String,
  arg_2: Uuid,
) -> Result(pog.Returned(CreateOrganizationRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, uuid_decoder())
    use name <- decode.field(1, decode.string)
    use owner_user_id <- decode.field(2, uuid_decoder())
    use created_at <- decode.field(3, pog.timestamp_decoder())
    decode.success(CreateOrganizationRow(
      id:,
      name:,
      owner_user_id:,
      created_at:,
    ))
  }

  "-- Create an organization and return the full row.
insert into organizations (name, owner_user_id)
values ($1, $2)
returning id, name, owner_user_id, created_at;
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.text(uuid.to_string(arg_2)))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `create_project` query
/// defined in `./src/control_plane/persistence/sql/create_project.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type CreateProjectRow {
  CreateProjectRow(id: Uuid, org_id: Uuid, name: String, created_at: Timestamp)
}

/// Create a project inside an organization and return the full row.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn create_project(
  db: pog.Connection,
  arg_1: Uuid,
  arg_2: String,
) -> Result(pog.Returned(CreateProjectRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, uuid_decoder())
    use org_id <- decode.field(1, uuid_decoder())
    use name <- decode.field(2, decode.string)
    use created_at <- decode.field(3, pog.timestamp_decoder())
    decode.success(CreateProjectRow(id:, org_id:, name:, created_at:))
  }

  "-- Create a project inside an organization and return the full row.
insert into projects (org_id, name)
values ($1, $2)
returning id, org_id, name, created_at;
"
  |> pog.query
  |> pog.parameter(pog.text(uuid.to_string(arg_1)))
  |> pog.parameter(pog.text(arg_2))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `create_region` query
/// defined in `./src/control_plane/persistence/sql/create_region.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type CreateRegionRow {
  CreateRegionRow(id: Uuid, name: String, provider: String, region_index: Int)
}

/// Create a region and return the full row, including the region_index
/// WireGuard overlay-IP assignment partitions on (see docs/wireguard-mesh.md).
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn create_region(
  db: pog.Connection,
  arg_1: String,
  arg_2: String,
) -> Result(pog.Returned(CreateRegionRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, uuid_decoder())
    use name <- decode.field(1, decode.string)
    use provider <- decode.field(2, decode.string)
    use region_index <- decode.field(3, decode.int)
    decode.success(CreateRegionRow(id:, name:, provider:, region_index:))
  }

  "-- Create a region and return the full row, including the region_index
-- WireGuard overlay-IP assignment partitions on (see docs/wireguard-mesh.md).
insert into regions (name, provider)
values ($1, $2)
returning id, name, provider, region_index;
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.text(arg_2))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `create_release` query
/// defined in `./src/control_plane/persistence/sql/create_release.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type CreateReleaseRow {
  CreateReleaseRow(
    id: Uuid,
    app_id: Uuid,
    version: Int,
    artifact_ref: String,
    strategy: ReleaseStrategy,
    status: ReleaseStatus,
    previous_release_id: Option(Uuid),
    created_by: Uuid,
    created_at: Timestamp,
    build_log_ref: Option(String),
  )
}

/// Create a release that chains off an existing one. See
/// create_first_release.sql for why this is a separate query.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn create_release(
  db: pog.Connection,
  arg_1: Uuid,
  arg_2: Int,
  arg_3: String,
  arg_4: ReleaseStrategy,
  arg_5: Uuid,
  arg_6: Uuid,
) -> Result(pog.Returned(CreateReleaseRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, uuid_decoder())
    use app_id <- decode.field(1, uuid_decoder())
    use version <- decode.field(2, decode.int)
    use artifact_ref <- decode.field(3, decode.string)
    use strategy <- decode.field(4, release_strategy_decoder())
    use status <- decode.field(5, release_status_decoder())
    use previous_release_id <- decode.field(6, decode.optional(uuid_decoder()))
    use created_by <- decode.field(7, uuid_decoder())
    use created_at <- decode.field(8, pog.timestamp_decoder())
    use build_log_ref <- decode.field(9, decode.optional(decode.string))
    decode.success(CreateReleaseRow(
      id:,
      app_id:,
      version:,
      artifact_ref:,
      strategy:,
      status:,
      previous_release_id:,
      created_by:,
      created_at:,
      build_log_ref:,
    ))
  }

  "-- Create a release that chains off an existing one. See
-- create_first_release.sql for why this is a separate query.
insert into releases (app_id, version, artifact_ref, strategy, previous_release_id, created_by)
values ($1, $2, $3, $4, $5, $6)
returning id, app_id, version, artifact_ref, strategy, status, previous_release_id, created_by, created_at, build_log_ref;
"
  |> pog.query
  |> pog.parameter(pog.text(uuid.to_string(arg_1)))
  |> pog.parameter(pog.int(arg_2))
  |> pog.parameter(pog.text(arg_3))
  |> pog.parameter(release_strategy_encoder(arg_4))
  |> pog.parameter(pog.text(uuid.to_string(arg_5)))
  |> pog.parameter(pog.text(uuid.to_string(arg_6)))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `get_application_by_id` query
/// defined in `./src/control_plane/persistence/sql/get_application_by_id.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type GetApplicationByIdRow {
  GetApplicationByIdRow(
    id: Uuid,
    project_id: Uuid,
    name: String,
    source_repo_url: String,
    source_subdirectory: String,
    created_at: Timestamp,
  )
}

/// Fetch a single application by id.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn get_application_by_id(
  db: pog.Connection,
  arg_1: Uuid,
) -> Result(pog.Returned(GetApplicationByIdRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, uuid_decoder())
    use project_id <- decode.field(1, uuid_decoder())
    use name <- decode.field(2, decode.string)
    use source_repo_url <- decode.field(3, decode.string)
    use source_subdirectory <- decode.field(4, decode.string)
    use created_at <- decode.field(5, pog.timestamp_decoder())
    decode.success(GetApplicationByIdRow(
      id:,
      project_id:,
      name:,
      source_repo_url:,
      source_subdirectory:,
      created_at:,
    ))
  }

  "-- Fetch a single application by id.
select id, project_id, name, source_repo_url, source_subdirectory, created_at
from applications
where id = $1;
"
  |> pog.query
  |> pog.parameter(pog.text(uuid.to_string(arg_1)))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `get_node_by_id` query
/// defined in `./src/control_plane/persistence/sql/get_node_by_id.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type GetNodeByIdRow {
  GetNodeByIdRow(
    id: Uuid,
    region_id: Uuid,
    hostname: String,
    erlang_node_name: String,
    mesh_public_key: String,
    mesh_ip: String,
    agent_version: String,
    cpu_millicores: Int,
    memory_mb: Int,
    health_status: NodeHealthStatus,
    last_heartbeat_at: Option(Timestamp),
    decommissioned_at: Option(Timestamp),
    created_at: Timestamp,
    dist_cookie: String,
    wg_listen_port: Int,
  )
}

/// Fetch a single node by id.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn get_node_by_id(
  db: pog.Connection,
  arg_1: Uuid,
) -> Result(pog.Returned(GetNodeByIdRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, uuid_decoder())
    use region_id <- decode.field(1, uuid_decoder())
    use hostname <- decode.field(2, decode.string)
    use erlang_node_name <- decode.field(3, decode.string)
    use mesh_public_key <- decode.field(4, decode.string)
    use mesh_ip <- decode.field(5, decode.string)
    use agent_version <- decode.field(6, decode.string)
    use cpu_millicores <- decode.field(7, decode.int)
    use memory_mb <- decode.field(8, decode.int)
    use health_status <- decode.field(9, node_health_status_decoder())
    use last_heartbeat_at <- decode.field(
      10,
      decode.optional(pog.timestamp_decoder()),
    )
    use decommissioned_at <- decode.field(
      11,
      decode.optional(pog.timestamp_decoder()),
    )
    use created_at <- decode.field(12, pog.timestamp_decoder())
    use dist_cookie <- decode.field(13, decode.string)
    use wg_listen_port <- decode.field(14, decode.int)
    decode.success(GetNodeByIdRow(
      id:,
      region_id:,
      hostname:,
      erlang_node_name:,
      mesh_public_key:,
      mesh_ip:,
      agent_version:,
      cpu_millicores:,
      memory_mb:,
      health_status:,
      last_heartbeat_at:,
      decommissioned_at:,
      created_at:,
      dist_cookie:,
      wg_listen_port:,
    ))
  }

  "-- Fetch a single node by id.
select id, region_id, hostname, erlang_node_name, mesh_public_key, mesh_ip, agent_version, cpu_millicores, memory_mb, health_status, last_heartbeat_at, decommissioned_at, created_at, dist_cookie, wg_listen_port
from nodes
where id = $1;
"
  |> pog.query
  |> pog.parameter(pog.text(uuid.to_string(arg_1)))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `get_organization_by_id` query
/// defined in `./src/control_plane/persistence/sql/get_organization_by_id.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type GetOrganizationByIdRow {
  GetOrganizationByIdRow(
    id: Uuid,
    name: String,
    owner_user_id: Uuid,
    created_at: Timestamp,
  )
}

/// Fetch a single organization by id.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn get_organization_by_id(
  db: pog.Connection,
  arg_1: Uuid,
) -> Result(pog.Returned(GetOrganizationByIdRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, uuid_decoder())
    use name <- decode.field(1, decode.string)
    use owner_user_id <- decode.field(2, uuid_decoder())
    use created_at <- decode.field(3, pog.timestamp_decoder())
    decode.success(GetOrganizationByIdRow(
      id:,
      name:,
      owner_user_id:,
      created_at:,
    ))
  }

  "-- Fetch a single organization by id.
select id, name, owner_user_id, created_at
from organizations
where id = $1;
"
  |> pog.query
  |> pog.parameter(pog.text(uuid.to_string(arg_1)))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `get_project_by_id` query
/// defined in `./src/control_plane/persistence/sql/get_project_by_id.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type GetProjectByIdRow {
  GetProjectByIdRow(id: Uuid, org_id: Uuid, name: String, created_at: Timestamp)
}

/// Fetch a single project by id.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn get_project_by_id(
  db: pog.Connection,
  arg_1: Uuid,
) -> Result(pog.Returned(GetProjectByIdRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, uuid_decoder())
    use org_id <- decode.field(1, uuid_decoder())
    use name <- decode.field(2, decode.string)
    use created_at <- decode.field(3, pog.timestamp_decoder())
    decode.success(GetProjectByIdRow(id:, org_id:, name:, created_at:))
  }

  "-- Fetch a single project by id.
select id, org_id, name, created_at
from projects
where id = $1;
"
  |> pog.query
  |> pog.parameter(pog.text(uuid.to_string(arg_1)))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `get_region_by_id` query
/// defined in `./src/control_plane/persistence/sql/get_region_by_id.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type GetRegionByIdRow {
  GetRegionByIdRow(id: Uuid, name: String, provider: String, region_index: Int)
}

/// Fetch a single region by id.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn get_region_by_id(
  db: pog.Connection,
  arg_1: Uuid,
) -> Result(pog.Returned(GetRegionByIdRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, uuid_decoder())
    use name <- decode.field(1, decode.string)
    use provider <- decode.field(2, decode.string)
    use region_index <- decode.field(3, decode.int)
    decode.success(GetRegionByIdRow(id:, name:, provider:, region_index:))
  }

  "-- Fetch a single region by id.
select id, name, provider, region_index
from regions
where id = $1;
"
  |> pog.query
  |> pog.parameter(pog.text(uuid.to_string(arg_1)))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `get_release_by_id` query
/// defined in `./src/control_plane/persistence/sql/get_release_by_id.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type GetReleaseByIdRow {
  GetReleaseByIdRow(
    id: Uuid,
    app_id: Uuid,
    version: Int,
    artifact_ref: String,
    strategy: ReleaseStrategy,
    status: ReleaseStatus,
    previous_release_id: Option(Uuid),
    created_by: Uuid,
    created_at: Timestamp,
    build_log_ref: Option(String),
  )
}

/// Fetch a single release by id.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn get_release_by_id(
  db: pog.Connection,
  arg_1: Uuid,
) -> Result(pog.Returned(GetReleaseByIdRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, uuid_decoder())
    use app_id <- decode.field(1, uuid_decoder())
    use version <- decode.field(2, decode.int)
    use artifact_ref <- decode.field(3, decode.string)
    use strategy <- decode.field(4, release_strategy_decoder())
    use status <- decode.field(5, release_status_decoder())
    use previous_release_id <- decode.field(6, decode.optional(uuid_decoder()))
    use created_by <- decode.field(7, uuid_decoder())
    use created_at <- decode.field(8, pog.timestamp_decoder())
    use build_log_ref <- decode.field(9, decode.optional(decode.string))
    decode.success(GetReleaseByIdRow(
      id:,
      app_id:,
      version:,
      artifact_ref:,
      strategy:,
      status:,
      previous_release_id:,
      created_by:,
      created_at:,
      build_log_ref:,
    ))
  }

  "-- Fetch a single release by id.
select id, app_id, version, artifact_ref, strategy, status, previous_release_id, created_by, created_at, build_log_ref
from releases
where id = $1;
"
  |> pog.query
  |> pog.parameter(pog.text(uuid.to_string(arg_1)))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `list_all_nodes` query
/// defined in `./src/control_plane/persistence/sql/list_all_nodes.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type ListAllNodesRow {
  ListAllNodesRow(
    id: Uuid,
    region_id: Uuid,
    hostname: String,
    erlang_node_name: String,
    mesh_public_key: String,
    mesh_ip: String,
    agent_version: String,
    cpu_millicores: Int,
    memory_mb: Int,
    health_status: NodeHealthStatus,
    last_heartbeat_at: Option(Timestamp),
    decommissioned_at: Option(Timestamp),
    created_at: Timestamp,
    dist_cookie: String,
    wg_listen_port: Int,
  )
}

/// List every registered node, regardless of region. Used by the
/// clustering subsystem to reconcile its connections against the full
/// fleet on boot (see control-plane/docs/clustering.md).
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn list_all_nodes(
  db: pog.Connection,
) -> Result(pog.Returned(ListAllNodesRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, uuid_decoder())
    use region_id <- decode.field(1, uuid_decoder())
    use hostname <- decode.field(2, decode.string)
    use erlang_node_name <- decode.field(3, decode.string)
    use mesh_public_key <- decode.field(4, decode.string)
    use mesh_ip <- decode.field(5, decode.string)
    use agent_version <- decode.field(6, decode.string)
    use cpu_millicores <- decode.field(7, decode.int)
    use memory_mb <- decode.field(8, decode.int)
    use health_status <- decode.field(9, node_health_status_decoder())
    use last_heartbeat_at <- decode.field(
      10,
      decode.optional(pog.timestamp_decoder()),
    )
    use decommissioned_at <- decode.field(
      11,
      decode.optional(pog.timestamp_decoder()),
    )
    use created_at <- decode.field(12, pog.timestamp_decoder())
    use dist_cookie <- decode.field(13, decode.string)
    use wg_listen_port <- decode.field(14, decode.int)
    decode.success(ListAllNodesRow(
      id:,
      region_id:,
      hostname:,
      erlang_node_name:,
      mesh_public_key:,
      mesh_ip:,
      agent_version:,
      cpu_millicores:,
      memory_mb:,
      health_status:,
      last_heartbeat_at:,
      decommissioned_at:,
      created_at:,
      dist_cookie:,
      wg_listen_port:,
    ))
  }

  "-- List every registered node, regardless of region. Used by the
-- clustering subsystem to reconcile its connections against the full
-- fleet on boot (see control-plane/docs/clustering.md).
select id, region_id, hostname, erlang_node_name, mesh_public_key, mesh_ip, agent_version, cpu_millicores, memory_mb, health_status, last_heartbeat_at, decommissioned_at, created_at, dist_cookie, wg_listen_port
from nodes
where decommissioned_at is null
order by created_at desc;
"
  |> pog.query
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `list_nodes_for_region` query
/// defined in `./src/control_plane/persistence/sql/list_nodes_for_region.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type ListNodesForRegionRow {
  ListNodesForRegionRow(
    id: Uuid,
    region_id: Uuid,
    hostname: String,
    erlang_node_name: String,
    mesh_public_key: String,
    mesh_ip: String,
    agent_version: String,
    cpu_millicores: Int,
    memory_mb: Int,
    health_status: NodeHealthStatus,
    last_heartbeat_at: Option(Timestamp),
    decommissioned_at: Option(Timestamp),
    created_at: Timestamp,
    dist_cookie: String,
    wg_listen_port: Int,
  )
}

/// List all nodes in a region.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn list_nodes_for_region(
  db: pog.Connection,
  region_id: Uuid,
) -> Result(pog.Returned(ListNodesForRegionRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, uuid_decoder())
    use region_id <- decode.field(1, uuid_decoder())
    use hostname <- decode.field(2, decode.string)
    use erlang_node_name <- decode.field(3, decode.string)
    use mesh_public_key <- decode.field(4, decode.string)
    use mesh_ip <- decode.field(5, decode.string)
    use agent_version <- decode.field(6, decode.string)
    use cpu_millicores <- decode.field(7, decode.int)
    use memory_mb <- decode.field(8, decode.int)
    use health_status <- decode.field(9, node_health_status_decoder())
    use last_heartbeat_at <- decode.field(
      10,
      decode.optional(pog.timestamp_decoder()),
    )
    use decommissioned_at <- decode.field(
      11,
      decode.optional(pog.timestamp_decoder()),
    )
    use created_at <- decode.field(12, pog.timestamp_decoder())
    use dist_cookie <- decode.field(13, decode.string)
    use wg_listen_port <- decode.field(14, decode.int)
    decode.success(ListNodesForRegionRow(
      id:,
      region_id:,
      hostname:,
      erlang_node_name:,
      mesh_public_key:,
      mesh_ip:,
      agent_version:,
      cpu_millicores:,
      memory_mb:,
      health_status:,
      last_heartbeat_at:,
      decommissioned_at:,
      created_at:,
      dist_cookie:,
      wg_listen_port:,
    ))
  }

  "-- List all nodes in a region.
select id, region_id, hostname, erlang_node_name, mesh_public_key, mesh_ip, agent_version, cpu_millicores, memory_mb, health_status, last_heartbeat_at, decommissioned_at, created_at, dist_cookie, wg_listen_port
from nodes
where region_id = $1
order by created_at desc;
"
  |> pog.query
  |> pog.parameter(pog.text(uuid.to_string(region_id)))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `list_organizations` query
/// defined in `./src/control_plane/persistence/sql/list_organizations.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type ListOrganizationsRow {
  ListOrganizationsRow(
    id: Uuid,
    name: String,
    owner_user_id: Uuid,
    created_at: Timestamp,
  )
}

/// List all organizations, most recently created first.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn list_organizations(
  db: pog.Connection,
) -> Result(pog.Returned(ListOrganizationsRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, uuid_decoder())
    use name <- decode.field(1, decode.string)
    use owner_user_id <- decode.field(2, uuid_decoder())
    use created_at <- decode.field(3, pog.timestamp_decoder())
    decode.success(ListOrganizationsRow(id:, name:, owner_user_id:, created_at:))
  }

  "-- List all organizations, most recently created first.
select id, name, owner_user_id, created_at
from organizations
order by created_at desc;
"
  |> pog.query
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `list_projects_for_org` query
/// defined in `./src/control_plane/persistence/sql/list_projects_for_org.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type ListProjectsForOrgRow {
  ListProjectsForOrgRow(
    id: Uuid,
    org_id: Uuid,
    name: String,
    created_at: Timestamp,
  )
}

/// List all projects belonging to an organization.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn list_projects_for_org(
  db: pog.Connection,
  org_id: Uuid,
) -> Result(pog.Returned(ListProjectsForOrgRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, uuid_decoder())
    use org_id <- decode.field(1, uuid_decoder())
    use name <- decode.field(2, decode.string)
    use created_at <- decode.field(3, pog.timestamp_decoder())
    decode.success(ListProjectsForOrgRow(id:, org_id:, name:, created_at:))
  }

  "-- List all projects belonging to an organization.
select id, org_id, name, created_at
from projects
where org_id = $1
order by created_at desc;
"
  |> pog.query
  |> pog.parameter(pog.text(uuid.to_string(org_id)))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `list_releases_for_application` query
/// defined in `./src/control_plane/persistence/sql/list_releases_for_application.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type ListReleasesForApplicationRow {
  ListReleasesForApplicationRow(
    id: Uuid,
    app_id: Uuid,
    version: Int,
    artifact_ref: String,
    strategy: ReleaseStrategy,
    status: ReleaseStatus,
    previous_release_id: Option(Uuid),
    created_by: Uuid,
    created_at: Timestamp,
    build_log_ref: Option(String),
  )
}

/// List all releases for an application, newest version first - this is
/// the chain that rollback/diffing walk (see docs/data-model.md §1b).
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn list_releases_for_application(
  db: pog.Connection,
  app_id: Uuid,
) -> Result(pog.Returned(ListReleasesForApplicationRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, uuid_decoder())
    use app_id <- decode.field(1, uuid_decoder())
    use version <- decode.field(2, decode.int)
    use artifact_ref <- decode.field(3, decode.string)
    use strategy <- decode.field(4, release_strategy_decoder())
    use status <- decode.field(5, release_status_decoder())
    use previous_release_id <- decode.field(6, decode.optional(uuid_decoder()))
    use created_by <- decode.field(7, uuid_decoder())
    use created_at <- decode.field(8, pog.timestamp_decoder())
    use build_log_ref <- decode.field(9, decode.optional(decode.string))
    decode.success(ListReleasesForApplicationRow(
      id:,
      app_id:,
      version:,
      artifact_ref:,
      strategy:,
      status:,
      previous_release_id:,
      created_by:,
      created_at:,
      build_log_ref:,
    ))
  }

  "-- List all releases for an application, newest version first - this is
-- the chain that rollback/diffing walk (see docs/data-model.md §1b).
select id, app_id, version, artifact_ref, strategy, status, previous_release_id, created_by, created_at, build_log_ref
from releases
where app_id = $1
order by version desc;
"
  |> pog.query
  |> pog.parameter(pog.text(uuid.to_string(app_id)))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `rename_organization` query
/// defined in `./src/control_plane/persistence/sql/rename_organization.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type RenameOrganizationRow {
  RenameOrganizationRow(
    id: Uuid,
    name: String,
    owner_user_id: Uuid,
    created_at: Timestamp,
  )
}

/// Rename an organization and return the updated row.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn rename_organization(
  db: pog.Connection,
  id: Uuid,
  name: String,
) -> Result(pog.Returned(RenameOrganizationRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, uuid_decoder())
    use name <- decode.field(1, decode.string)
    use owner_user_id <- decode.field(2, uuid_decoder())
    use created_at <- decode.field(3, pog.timestamp_decoder())
    decode.success(RenameOrganizationRow(
      id:,
      name:,
      owner_user_id:,
      created_at:,
    ))
  }

  "-- Rename an organization and return the updated row.
update organizations
set name = $2
where id = $1
returning id, name, owner_user_id, created_at;
"
  |> pog.query
  |> pog.parameter(pog.text(uuid.to_string(id)))
  |> pog.parameter(pog.text(name))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `rename_project` query
/// defined in `./src/control_plane/persistence/sql/rename_project.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type RenameProjectRow {
  RenameProjectRow(id: Uuid, org_id: Uuid, name: String, created_at: Timestamp)
}

/// Rename a project and return the updated row.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn rename_project(
  db: pog.Connection,
  id: Uuid,
  name: String,
) -> Result(pog.Returned(RenameProjectRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, uuid_decoder())
    use org_id <- decode.field(1, uuid_decoder())
    use name <- decode.field(2, decode.string)
    use created_at <- decode.field(3, pog.timestamp_decoder())
    decode.success(RenameProjectRow(id:, org_id:, name:, created_at:))
  }

  "-- Rename a project and return the updated row.
update projects
set name = $2
where id = $1
returning id, org_id, name, created_at;
"
  |> pog.query
  |> pog.parameter(pog.text(uuid.to_string(id)))
  |> pog.parameter(pog.text(name))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `update_node_health` query
/// defined in `./src/control_plane/persistence/sql/update_node_health.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type UpdateNodeHealthRow {
  UpdateNodeHealthRow(
    id: Uuid,
    region_id: Uuid,
    hostname: String,
    erlang_node_name: String,
    mesh_public_key: String,
    mesh_ip: String,
    agent_version: String,
    cpu_millicores: Int,
    memory_mb: Int,
    health_status: NodeHealthStatus,
    last_heartbeat_at: Option(Timestamp),
    decommissioned_at: Option(Timestamp),
    created_at: Timestamp,
    dist_cookie: String,
    wg_listen_port: Int,
  )
}

/// Update a node's health status and heartbeat timestamp.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn update_node_health(
  db: pog.Connection,
  id: Uuid,
  arg_2: NodeHealthStatus,
) -> Result(pog.Returned(UpdateNodeHealthRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, uuid_decoder())
    use region_id <- decode.field(1, uuid_decoder())
    use hostname <- decode.field(2, decode.string)
    use erlang_node_name <- decode.field(3, decode.string)
    use mesh_public_key <- decode.field(4, decode.string)
    use mesh_ip <- decode.field(5, decode.string)
    use agent_version <- decode.field(6, decode.string)
    use cpu_millicores <- decode.field(7, decode.int)
    use memory_mb <- decode.field(8, decode.int)
    use health_status <- decode.field(9, node_health_status_decoder())
    use last_heartbeat_at <- decode.field(
      10,
      decode.optional(pog.timestamp_decoder()),
    )
    use decommissioned_at <- decode.field(
      11,
      decode.optional(pog.timestamp_decoder()),
    )
    use created_at <- decode.field(12, pog.timestamp_decoder())
    use dist_cookie <- decode.field(13, decode.string)
    use wg_listen_port <- decode.field(14, decode.int)
    decode.success(UpdateNodeHealthRow(
      id:,
      region_id:,
      hostname:,
      erlang_node_name:,
      mesh_public_key:,
      mesh_ip:,
      agent_version:,
      cpu_millicores:,
      memory_mb:,
      health_status:,
      last_heartbeat_at:,
      decommissioned_at:,
      created_at:,
      dist_cookie:,
      wg_listen_port:,
    ))
  }

  "-- Update a node's health status and heartbeat timestamp.
update nodes
set health_status = $2, last_heartbeat_at = (now() at time zone 'utc')
where id = $1
returning id, region_id, hostname, erlang_node_name, mesh_public_key, mesh_ip, agent_version, cpu_millicores, memory_mb, health_status, last_heartbeat_at, decommissioned_at, created_at, dist_cookie, wg_listen_port;
"
  |> pog.query
  |> pog.parameter(pog.text(uuid.to_string(id)))
  |> pog.parameter(node_health_status_encoder(arg_2))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `update_release_status` query
/// defined in `./src/control_plane/persistence/sql/update_release_status.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type UpdateReleaseStatusRow {
  UpdateReleaseStatusRow(
    id: Uuid,
    app_id: Uuid,
    version: Int,
    artifact_ref: String,
    strategy: ReleaseStrategy,
    status: ReleaseStatus,
    previous_release_id: Option(Uuid),
    created_by: Uuid,
    created_at: Timestamp,
    build_log_ref: Option(String),
  )
}

/// Update a release's build-lifecycle status (pending/building/built/failed).
/// Deliberately not "is this running anywhere" - that's Placement/Instance's
/// job, see docs/data-model.md §2.6.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn update_release_status(
  db: pog.Connection,
  id: Uuid,
  status: ReleaseStatus,
) -> Result(pog.Returned(UpdateReleaseStatusRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, uuid_decoder())
    use app_id <- decode.field(1, uuid_decoder())
    use version <- decode.field(2, decode.int)
    use artifact_ref <- decode.field(3, decode.string)
    use strategy <- decode.field(4, release_strategy_decoder())
    use status <- decode.field(5, release_status_decoder())
    use previous_release_id <- decode.field(6, decode.optional(uuid_decoder()))
    use created_by <- decode.field(7, uuid_decoder())
    use created_at <- decode.field(8, pog.timestamp_decoder())
    use build_log_ref <- decode.field(9, decode.optional(decode.string))
    decode.success(UpdateReleaseStatusRow(
      id:,
      app_id:,
      version:,
      artifact_ref:,
      strategy:,
      status:,
      previous_release_id:,
      created_by:,
      created_at:,
      build_log_ref:,
    ))
  }

  "-- Update a release's build-lifecycle status (pending/building/built/failed).
-- Deliberately not \"is this running anywhere\" - that's Placement/Instance's
-- job, see docs/data-model.md §2.6.
update releases
set status = $2
where id = $1
returning id, app_id, version, artifact_ref, strategy, status, previous_release_id, created_by, created_at, build_log_ref;
"
  |> pog.query
  |> pog.parameter(pog.text(uuid.to_string(id)))
  |> pog.parameter(release_status_encoder(status))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

// --- Enums -------------------------------------------------------------------

/// Corresponds to the Postgres `node_health_status` enum.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type NodeHealthStatus {
  Unreachable
  Degraded
  Healthy
}

fn node_health_status_decoder() -> decode.Decoder(NodeHealthStatus) {
  use node_health_status <- decode.then(decode.string)
  case node_health_status {
    "unreachable" -> decode.success(Unreachable)
    "degraded" -> decode.success(Degraded)
    "healthy" -> decode.success(Healthy)
    _ -> decode.failure(Unreachable, "NodeHealthStatus")
  }
}

fn node_health_status_encoder(node_health_status) -> pog.Value {
  case node_health_status {
    Unreachable -> "unreachable"
    Degraded -> "degraded"
    Healthy -> "healthy"
  }
  |> pog.text
}

/// Corresponds to the Postgres `release_status` enum.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type ReleaseStatus {
  Failed
  Built
  Building
  Pending
}

fn release_status_decoder() -> decode.Decoder(ReleaseStatus) {
  use release_status <- decode.then(decode.string)
  case release_status {
    "failed" -> decode.success(Failed)
    "built" -> decode.success(Built)
    "building" -> decode.success(Building)
    "pending" -> decode.success(Pending)
    _ -> decode.failure(Failed, "ReleaseStatus")
  }
}

fn release_status_encoder(release_status) -> pog.Value {
  case release_status {
    Failed -> "failed"
    Built -> "built"
    Building -> "building"
    Pending -> "pending"
  }
  |> pog.text
}

/// Corresponds to the Postgres `release_strategy` enum.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type ReleaseStrategy {
  Hot
  Cold
}

fn release_strategy_decoder() -> decode.Decoder(ReleaseStrategy) {
  use release_strategy <- decode.then(decode.string)
  case release_strategy {
    "hot" -> decode.success(Hot)
    "cold" -> decode.success(Cold)
    _ -> decode.failure(Hot, "ReleaseStrategy")
  }
}

fn release_strategy_encoder(release_strategy) -> pog.Value {
  case release_strategy {
    Hot -> "hot"
    Cold -> "cold"
  }
  |> pog.text
}

// --- Encoding/decoding utils -------------------------------------------------

/// A decoder to decode `Uuid`s coming from a Postgres query.
///
fn uuid_decoder() {
  use bit_array <- decode.then(decode.bit_array)
  case uuid.from_bit_array(bit_array) {
    Ok(uuid) -> decode.success(uuid)
    Error(_) -> decode.failure(uuid.v7(), "Uuid")
  }
}
