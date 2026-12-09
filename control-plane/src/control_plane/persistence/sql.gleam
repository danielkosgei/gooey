//// This module contains the code to run the sql queries defined in
//// `./src/control_plane/persistence/sql`.
//// > 🐿️ This module was generated automatically using v4.7.0 of
//// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
////

import gleam/dynamic/decode
import gleam/json.{type Json}
import gleam/option.{type Option}
import gleam/time/timestamp.{type Timestamp}
import pog
import youid/uuid.{type Uuid}

/// A row you get from running the `acquire_domain_lease` query
/// defined in `./src/control_plane/persistence/sql/acquire_domain_lease.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type AcquireDomainLeaseRow {
  AcquireDomainLeaseRow(domain: String)
}

/// Takes the issuance lease for one domain if nobody else holds a live one
/// (or this owner already does): at most one issuer per domain across all
/// control-plane nodes. No row back = someone else holds it.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn acquire_domain_lease(
  db: pog.Connection,
  domain: String,
  arg_2: String,
  arg_3: Float,
) -> Result(pog.Returned(AcquireDomainLeaseRow), pog.QueryError) {
  let decoder = {
    use domain <- decode.field(0, decode.string)
    decode.success(AcquireDomainLeaseRow(domain:))
  }

  "-- Takes the issuance lease for one domain if nobody else holds a live one
-- (or this owner already does): at most one issuer per domain across all
-- control-plane nodes. No row back = someone else holds it.
update domains
set lease_owner = $2,
    lease_until = (now() at time zone 'utc') + make_interval(secs => $3)
where domain = $1
  and (lease_until is null or lease_until < (now() at time zone 'utc') or lease_owner = $2)
returning domain;
"
  |> pog.query
  |> pog.parameter(pog.text(domain))
  |> pog.parameter(pog.text(arg_2))
  |> pog.parameter(pog.float(arg_3))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `attach_domain` query
/// defined in `./src/control_plane/persistence/sql/attach_domain.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type AttachDomainRow {
  AttachDomainRow(
    domain: String,
    app_id: Option(Uuid),
    kind: DomainKind,
    target_port: Int,
    status: CertStatus,
    cert_chain_pem: Option(String),
    cert_key_sealed: Option(BitArray),
    not_before: Option(Timestamp),
    not_after: Option(Timestamp),
    renew_after: Option(Timestamp),
    last_error: Option(String),
    failures: Int,
    next_attempt_at: Timestamp,
    lease_owner: Option(String),
    lease_until: Option(Timestamp),
  )
}

/// Attaches a domain (already normalised) to an app, or records the
/// platform wildcard. Starts at 'awaiting_dns'; the issuer takes it from
/// there.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn attach_domain(
  db: pog.Connection,
  arg_1: String,
  arg_2: Uuid,
  arg_3: DomainKind,
  arg_4: Int,
) -> Result(pog.Returned(AttachDomainRow), pog.QueryError) {
  let decoder = {
    use domain <- decode.field(0, decode.string)
    use app_id <- decode.field(1, decode.optional(uuid_decoder()))
    use kind <- decode.field(2, domain_kind_decoder())
    use target_port <- decode.field(3, decode.int)
    use status <- decode.field(4, cert_status_decoder())
    use cert_chain_pem <- decode.field(5, decode.optional(decode.string))
    use cert_key_sealed <- decode.field(6, decode.optional(decode.bit_array))
    use not_before <- decode.field(7, decode.optional(pog.timestamp_decoder()))
    use not_after <- decode.field(8, decode.optional(pog.timestamp_decoder()))
    use renew_after <- decode.field(9, decode.optional(pog.timestamp_decoder()))
    use last_error <- decode.field(10, decode.optional(decode.string))
    use failures <- decode.field(11, decode.int)
    use next_attempt_at <- decode.field(12, pog.timestamp_decoder())
    use lease_owner <- decode.field(13, decode.optional(decode.string))
    use lease_until <- decode.field(
      14,
      decode.optional(pog.timestamp_decoder()),
    )
    decode.success(AttachDomainRow(
      domain:,
      app_id:,
      kind:,
      target_port:,
      status:,
      cert_chain_pem:,
      cert_key_sealed:,
      not_before:,
      not_after:,
      renew_after:,
      last_error:,
      failures:,
      next_attempt_at:,
      lease_owner:,
      lease_until:,
    ))
  }

  "-- Attaches a domain (already normalised) to an app, or records the
-- platform wildcard. Starts at 'awaiting_dns'; the issuer takes it from
-- there.
insert into domains (domain, app_id, kind, target_port)
values ($1, $2, $3, $4)
returning domain, app_id, kind, target_port, status, cert_chain_pem, cert_key_sealed, not_before, not_after, renew_after, last_error, failures, next_attempt_at, lease_owner, lease_until;
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.text(uuid.to_string(arg_2)))
  |> pog.parameter(domain_kind_encoder(arg_3))
  |> pog.parameter(pog.int(arg_4))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `attach_platform_wildcard` query
/// defined in `./src/control_plane/persistence/sql/attach_platform_wildcard.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type AttachPlatformWildcardRow {
  AttachPlatformWildcardRow(
    domain: String,
    app_id: Option(Uuid),
    kind: DomainKind,
    target_port: Int,
    status: CertStatus,
    cert_chain_pem: Option(String),
    cert_key_sealed: Option(BitArray),
    not_before: Option(Timestamp),
    not_after: Option(Timestamp),
    renew_after: Option(Timestamp),
    last_error: Option(String),
    failures: Int,
    next_attempt_at: Timestamp,
    lease_owner: Option(String),
    lease_until: Option(Timestamp),
  )
}

/// Records the platform wildcard (`*.<platform domain>`): no app - every
/// app's `<name>.<platform domain>` is served from its one certificate,
/// obtained with DNS-01.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn attach_platform_wildcard(
  db: pog.Connection,
  arg_1: String,
) -> Result(pog.Returned(AttachPlatformWildcardRow), pog.QueryError) {
  let decoder = {
    use domain <- decode.field(0, decode.string)
    use app_id <- decode.field(1, decode.optional(uuid_decoder()))
    use kind <- decode.field(2, domain_kind_decoder())
    use target_port <- decode.field(3, decode.int)
    use status <- decode.field(4, cert_status_decoder())
    use cert_chain_pem <- decode.field(5, decode.optional(decode.string))
    use cert_key_sealed <- decode.field(6, decode.optional(decode.bit_array))
    use not_before <- decode.field(7, decode.optional(pog.timestamp_decoder()))
    use not_after <- decode.field(8, decode.optional(pog.timestamp_decoder()))
    use renew_after <- decode.field(9, decode.optional(pog.timestamp_decoder()))
    use last_error <- decode.field(10, decode.optional(decode.string))
    use failures <- decode.field(11, decode.int)
    use next_attempt_at <- decode.field(12, pog.timestamp_decoder())
    use lease_owner <- decode.field(13, decode.optional(decode.string))
    use lease_until <- decode.field(
      14,
      decode.optional(pog.timestamp_decoder()),
    )
    decode.success(AttachPlatformWildcardRow(
      domain:,
      app_id:,
      kind:,
      target_port:,
      status:,
      cert_chain_pem:,
      cert_key_sealed:,
      not_before:,
      not_after:,
      renew_after:,
      last_error:,
      failures:,
      next_attempt_at:,
      lease_owner:,
      lease_until:,
    ))
  }

  "-- Records the platform wildcard (`*.<platform domain>`): no app - every
-- app's `<name>.<platform domain>` is served from its one certificate,
-- obtained with DNS-01.
insert into domains (domain, kind, target_port)
values ($1, 'platform_wildcard', 0)
on conflict (domain) do nothing
returning domain, app_id, kind, target_port, status, cert_chain_pem, cert_key_sealed, not_before, not_after, renew_after, last_error, failures, next_attempt_at, lease_owner, lease_until;
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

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

/// A row you get from running the `count_active_instances_by_node` query
/// defined in `./src/control_plane/persistence/sql/count_active_instances_by_node.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type CountActiveInstancesByNodeRow {
  CountActiveInstancesByNodeRow(node_id: Uuid, active_count: Int)
}

/// Fleet-wide active (starting or running - anything actually consuming
/// a node's capacity right now) instance counts, grouped by node - one
/// query for the whole fleet rather than one per node, since this is
/// what resyncs the scheduler's capacity view before every placement
/// decision (see control_plane/deploy.gleam). A node with zero active
/// instances doesn't appear in the result at all - the caller treats a
/// missing node_id as a count of zero.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn count_active_instances_by_node(
  db: pog.Connection,
) -> Result(pog.Returned(CountActiveInstancesByNodeRow), pog.QueryError) {
  let decoder = {
    use node_id <- decode.field(0, uuid_decoder())
    use active_count <- decode.field(1, decode.int)
    decode.success(CountActiveInstancesByNodeRow(node_id:, active_count:))
  }

  "-- Fleet-wide active (starting or running - anything actually consuming
-- a node's capacity right now) instance counts, grouped by node - one
-- query for the whole fleet rather than one per node, since this is
-- what resyncs the scheduler's capacity view before every placement
-- decision (see control_plane/deploy.gleam). A node with zero active
-- instances doesn't appear in the result at all - the caller treats a
-- missing node_id as a count of zero.
select node_id, count(*) as active_count
from instances
where status in ('starting', 'running')
group by node_id;
"
  |> pog.query
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `count_failed_hot_deploys_to_release` query
/// defined in `./src/control_plane/persistence/sql/count_failed_hot_deploys_to_release.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type CountFailedHotDeploysToReleaseRow {
  CountFailedHotDeploysToReleaseRow(failures: Int)
}

/// Earlier rollouts of this placement to this release that rolled back:
/// a release that failed once isn't retried automatically.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn count_failed_hot_deploys_to_release(
  db: pog.Connection,
  placement_id: Uuid,
  to_release_id: Uuid,
) -> Result(pog.Returned(CountFailedHotDeploysToReleaseRow), pog.QueryError) {
  let decoder = {
    use failures <- decode.field(0, decode.int)
    decode.success(CountFailedHotDeploysToReleaseRow(failures:))
  }

  "-- Earlier rollouts of this placement to this release that rolled back:
-- a release that failed once isn't retried automatically.
select count(*) as failures
from hot_deploys
where placement_id = $1
  and to_release_id = $2
  and status in ('rolled_back', 'rollback_failed');
"
  |> pog.query
  |> pog.parameter(pog.text(uuid.to_string(placement_id)))
  |> pog.parameter(pog.text(uuid.to_string(to_release_id)))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `count_recent_hot_rollbacks` query
/// defined in `./src/control_plane/persistence/sql/count_recent_hot_rollbacks.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type CountRecentHotRollbacksRow {
  CountRecentHotRollbacksRow(rollbacks: Int)
}

/// Rollouts of this placement that ended rolled back (or failing to roll
/// back) within the last $2 seconds - the cooldown before another one.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn count_recent_hot_rollbacks(
  db: pog.Connection,
  placement_id: Uuid,
  arg_2: Float,
) -> Result(pog.Returned(CountRecentHotRollbacksRow), pog.QueryError) {
  let decoder = {
    use rollbacks <- decode.field(0, decode.int)
    decode.success(CountRecentHotRollbacksRow(rollbacks:))
  }

  "-- Rollouts of this placement that ended rolled back (or failing to roll
-- back) within the last $2 seconds - the cooldown before another one.
select count(*) as rollbacks
from hot_deploys
where placement_id = $1
  and status in ('rolled_back', 'rollback_failed')
  and updated_at > (now() at time zone 'utc') - make_interval(secs => $2);
"
  |> pog.query
  |> pog.parameter(pog.text(uuid.to_string(placement_id)))
  |> pog.parameter(pog.float(arg_2))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `create_acme_account` query
/// defined in `./src/control_plane/persistence/sql/create_acme_account.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type CreateAcmeAccountRow {
  CreateAcmeAccountRow(directory_url: String)
}

/// First writer wins: if another node registered the account concurrently,
/// nothing is inserted and the caller re-reads the stored one.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn create_acme_account(
  db: pog.Connection,
  arg_1: String,
  arg_2: String,
  arg_3: BitArray,
) -> Result(pog.Returned(CreateAcmeAccountRow), pog.QueryError) {
  let decoder = {
    use directory_url <- decode.field(0, decode.string)
    decode.success(CreateAcmeAccountRow(directory_url:))
  }

  "-- First writer wins: if another node registered the account concurrently,
-- nothing is inserted and the caller re-reads the stored one.
insert into acme_accounts (directory_url, account_url, key_sealed)
values ($1, $2, $3)
on conflict (directory_url) do nothing
returning directory_url;
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.text(arg_2))
  |> pog.parameter(pog.bytea(arg_3))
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

/// A row you get from running the `create_hot_deploy` query
/// defined in `./src/control_plane/persistence/sql/create_hot_deploy.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type CreateHotDeployRow {
  CreateHotDeployRow(
    id: Uuid,
    placement_id: Uuid,
    from_release_id: Uuid,
    to_release_id: Uuid,
    release_app: String,
    from_vsn: String,
    to_vsn: String,
    package_source: String,
    package_sha256: String,
    status: HotUpgradeStatus,
    reason: Option(String),
    created_at: Timestamp,
    updated_at: Timestamp,
  )
}

/// Starts a hot rollout at 'upgrading'. Fails on the partial unique index
/// if the placement already has an active one - the deploy lock.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn create_hot_deploy(
  db: pog.Connection,
  arg_1: Uuid,
  arg_2: Uuid,
  arg_3: Uuid,
  arg_4: String,
  arg_5: String,
  arg_6: String,
  arg_7: String,
  arg_8: String,
) -> Result(pog.Returned(CreateHotDeployRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, uuid_decoder())
    use placement_id <- decode.field(1, uuid_decoder())
    use from_release_id <- decode.field(2, uuid_decoder())
    use to_release_id <- decode.field(3, uuid_decoder())
    use release_app <- decode.field(4, decode.string)
    use from_vsn <- decode.field(5, decode.string)
    use to_vsn <- decode.field(6, decode.string)
    use package_source <- decode.field(7, decode.string)
    use package_sha256 <- decode.field(8, decode.string)
    use status <- decode.field(9, hot_upgrade_status_decoder())
    use reason <- decode.field(10, decode.optional(decode.string))
    use created_at <- decode.field(11, pog.timestamp_decoder())
    use updated_at <- decode.field(12, pog.timestamp_decoder())
    decode.success(CreateHotDeployRow(
      id:,
      placement_id:,
      from_release_id:,
      to_release_id:,
      release_app:,
      from_vsn:,
      to_vsn:,
      package_source:,
      package_sha256:,
      status:,
      reason:,
      created_at:,
      updated_at:,
    ))
  }

  "-- Starts a hot rollout at 'upgrading'. Fails on the partial unique index
-- if the placement already has an active one - the deploy lock.
insert into hot_deploys
  (placement_id, from_release_id, to_release_id, release_app, from_vsn, to_vsn, package_source, package_sha256)
values ($1, $2, $3, $4, $5, $6, $7, $8)
returning id, placement_id, from_release_id, to_release_id, release_app, from_vsn, to_vsn, package_source, package_sha256, status, reason, created_at, updated_at;
"
  |> pog.query
  |> pog.parameter(pog.text(uuid.to_string(arg_1)))
  |> pog.parameter(pog.text(uuid.to_string(arg_2)))
  |> pog.parameter(pog.text(uuid.to_string(arg_3)))
  |> pog.parameter(pog.text(arg_4))
  |> pog.parameter(pog.text(arg_5))
  |> pog.parameter(pog.text(arg_6))
  |> pog.parameter(pog.text(arg_7))
  |> pog.parameter(pog.text(arg_8))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `create_hot_upgrade_attempt` query
/// defined in `./src/control_plane/persistence/sql/create_hot_upgrade_attempt.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type CreateHotUpgradeAttemptRow {
  CreateHotUpgradeAttemptRow(
    id: Uuid,
    instance_id: Uuid,
    from_release_id: Uuid,
    to_release_id: Uuid,
    status: HotUpgradeStatus,
    detail: Option(String),
    created_at: Timestamp,
    updated_at: Timestamp,
  )
}

/// Records a hot-upgrade attempt for one instance, always starting at
/// 'pending' (the table's own column default) - before node-agent is
/// even asked to relay the package, matching `create_instance.sql`'s
/// own "the row exists before the remote call" precedent.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn create_hot_upgrade_attempt(
  db: pog.Connection,
  arg_1: Uuid,
  arg_2: Uuid,
  arg_3: Uuid,
) -> Result(pog.Returned(CreateHotUpgradeAttemptRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, uuid_decoder())
    use instance_id <- decode.field(1, uuid_decoder())
    use from_release_id <- decode.field(2, uuid_decoder())
    use to_release_id <- decode.field(3, uuid_decoder())
    use status <- decode.field(4, hot_upgrade_status_decoder())
    use detail <- decode.field(5, decode.optional(decode.string))
    use created_at <- decode.field(6, pog.timestamp_decoder())
    use updated_at <- decode.field(7, pog.timestamp_decoder())
    decode.success(CreateHotUpgradeAttemptRow(
      id:,
      instance_id:,
      from_release_id:,
      to_release_id:,
      status:,
      detail:,
      created_at:,
      updated_at:,
    ))
  }

  "-- Records a hot-upgrade attempt for one instance, always starting at
-- 'pending' (the table's own column default) - before node-agent is
-- even asked to relay the package, matching `create_instance.sql`'s
-- own \"the row exists before the remote call\" precedent.
insert into hot_upgrade_attempts (instance_id, from_release_id, to_release_id)
values ($1, $2, $3)
returning id, instance_id, from_release_id, to_release_id, status, detail, created_at, updated_at;
"
  |> pog.query
  |> pog.parameter(pog.text(uuid.to_string(arg_1)))
  |> pog.parameter(pog.text(uuid.to_string(arg_2)))
  |> pog.parameter(pog.text(uuid.to_string(arg_3)))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `create_hot_upgrade_attempt_for_deploy` query
/// defined in `./src/control_plane/persistence/sql/create_hot_upgrade_attempt_for_deploy.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type CreateHotUpgradeAttemptForDeployRow {
  CreateHotUpgradeAttemptForDeployRow(
    id: Uuid,
    instance_id: Uuid,
    from_release_id: Uuid,
    to_release_id: Uuid,
    status: HotUpgradeStatus,
    detail: Option(String),
    created_at: Timestamp,
    updated_at: Timestamp,
  )
}

/// Records one instance's attempt within a hot rollout.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn create_hot_upgrade_attempt_for_deploy(
  db: pog.Connection,
  arg_1: Uuid,
  arg_2: Uuid,
  arg_3: Uuid,
  arg_4: Uuid,
) -> Result(pog.Returned(CreateHotUpgradeAttemptForDeployRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, uuid_decoder())
    use instance_id <- decode.field(1, uuid_decoder())
    use from_release_id <- decode.field(2, uuid_decoder())
    use to_release_id <- decode.field(3, uuid_decoder())
    use status <- decode.field(4, hot_upgrade_status_decoder())
    use detail <- decode.field(5, decode.optional(decode.string))
    use created_at <- decode.field(6, pog.timestamp_decoder())
    use updated_at <- decode.field(7, pog.timestamp_decoder())
    decode.success(CreateHotUpgradeAttemptForDeployRow(
      id:,
      instance_id:,
      from_release_id:,
      to_release_id:,
      status:,
      detail:,
      created_at:,
      updated_at:,
    ))
  }

  "-- Records one instance's attempt within a hot rollout.
insert into hot_upgrade_attempts (instance_id, from_release_id, to_release_id, hot_deploy_id)
values ($1, $2, $3, $4)
returning id, instance_id, from_release_id, to_release_id, status, detail, created_at, updated_at;
"
  |> pog.query
  |> pog.parameter(pog.text(uuid.to_string(arg_1)))
  |> pog.parameter(pog.text(uuid.to_string(arg_2)))
  |> pog.parameter(pog.text(uuid.to_string(arg_3)))
  |> pog.parameter(pog.text(uuid.to_string(arg_4)))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `create_hot_upgrade_event` query
/// defined in `./src/control_plane/persistence/sql/create_hot_upgrade_event.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type CreateHotUpgradeEventRow {
  CreateHotUpgradeEventRow(
    id: Uuid,
    attempt_id: Uuid,
    seq: Int,
    phase: String,
    detail: String,
    created_at: Timestamp,
  )
}

/// Appends one step to an attempt's event log. `seq` is chosen by the
/// caller (1, 2, 3 ... in the order the guest agent reported them).
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn create_hot_upgrade_event(
  db: pog.Connection,
  arg_1: Uuid,
  arg_2: Int,
  arg_3: String,
  arg_4: String,
) -> Result(pog.Returned(CreateHotUpgradeEventRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, uuid_decoder())
    use attempt_id <- decode.field(1, uuid_decoder())
    use seq <- decode.field(2, decode.int)
    use phase <- decode.field(3, decode.string)
    use detail <- decode.field(4, decode.string)
    use created_at <- decode.field(5, pog.timestamp_decoder())
    decode.success(CreateHotUpgradeEventRow(
      id:,
      attempt_id:,
      seq:,
      phase:,
      detail:,
      created_at:,
    ))
  }

  "-- Appends one step to an attempt's event log. `seq` is chosen by the
-- caller (1, 2, 3 ... in the order the guest agent reported them).
insert into hot_upgrade_events (attempt_id, seq, phase, detail)
values ($1, $2, $3, $4)
returning id, attempt_id, seq, phase, detail, created_at;
"
  |> pog.query
  |> pog.parameter(pog.text(uuid.to_string(arg_1)))
  |> pog.parameter(pog.int(arg_2))
  |> pog.parameter(pog.text(arg_3))
  |> pog.parameter(pog.text(arg_4))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `create_instance` query
/// defined in `./src/control_plane/persistence/sql/create_instance.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type CreateInstanceRow {
  CreateInstanceRow(
    id: Uuid,
    placement_id: Uuid,
    node_id: Uuid,
    release_id: Uuid,
    status: InstanceStatus,
    started_at: Timestamp,
  )
}

/// Records a new instance about to be provisioned - always created at
/// 'starting' (the column's own default), before the node agent has
/// even been asked to boot it, so a crash between "chose a node" and
/// "node agent confirmed the VM is up" still leaves a real, queryable
/// row rather than losing track of the attempt entirely.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn create_instance(
  db: pog.Connection,
  arg_1: Uuid,
  arg_2: Uuid,
  arg_3: Uuid,
) -> Result(pog.Returned(CreateInstanceRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, uuid_decoder())
    use placement_id <- decode.field(1, uuid_decoder())
    use node_id <- decode.field(2, uuid_decoder())
    use release_id <- decode.field(3, uuid_decoder())
    use status <- decode.field(4, instance_status_decoder())
    use started_at <- decode.field(5, pog.timestamp_decoder())
    decode.success(CreateInstanceRow(
      id:,
      placement_id:,
      node_id:,
      release_id:,
      status:,
      started_at:,
    ))
  }

  "-- Records a new instance about to be provisioned - always created at
-- 'starting' (the column's own default), before the node agent has
-- even been asked to boot it, so a crash between \"chose a node\" and
-- \"node agent confirmed the VM is up\" still leaves a real, queryable
-- row rather than losing track of the attempt entirely.
insert into instances (placement_id, node_id, release_id)
values ($1, $2, $3)
returning id, placement_id, node_id, release_id, status, started_at;
"
  |> pog.query
  |> pog.parameter(pog.text(uuid.to_string(arg_1)))
  |> pog.parameter(pog.text(uuid.to_string(arg_2)))
  |> pog.parameter(pog.text(uuid.to_string(arg_3)))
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

/// A row you get from running the `delete_acme_challenge` query
/// defined in `./src/control_plane/persistence/sql/delete_acme_challenge.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type DeleteAcmeChallengeRow {
  DeleteAcmeChallengeRow(token: String)
}

/// Runs the `delete_acme_challenge` query
/// defined in `./src/control_plane/persistence/sql/delete_acme_challenge.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn delete_acme_challenge(
  db: pog.Connection,
  token: String,
) -> Result(pog.Returned(DeleteAcmeChallengeRow), pog.QueryError) {
  let decoder = {
    use token <- decode.field(0, decode.string)
    decode.success(DeleteAcmeChallengeRow(token:))
  }

  "delete from acme_challenges
where token = $1
returning token;
"
  |> pog.query
  |> pog.parameter(pog.text(token))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `detach_domain` query
/// defined in `./src/control_plane/persistence/sql/detach_domain.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type DetachDomainRow {
  DetachDomainRow(domain: String)
}

/// Runs the `detach_domain` query
/// defined in `./src/control_plane/persistence/sql/detach_domain.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn detach_domain(
  db: pog.Connection,
  domain: String,
) -> Result(pog.Returned(DetachDomainRow), pog.QueryError) {
  let decoder = {
    use domain <- decode.field(0, decode.string)
    decode.success(DetachDomainRow(domain:))
  }

  "delete from domains
where domain = $1
returning domain;
"
  |> pog.query
  |> pog.parameter(pog.text(domain))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `get_acme_account` query
/// defined in `./src/control_plane/persistence/sql/get_acme_account.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type GetAcmeAccountRow {
  GetAcmeAccountRow(
    directory_url: String,
    account_url: String,
    key_sealed: BitArray,
  )
}

/// Runs the `get_acme_account` query
/// defined in `./src/control_plane/persistence/sql/get_acme_account.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn get_acme_account(
  db: pog.Connection,
  arg_1: String,
) -> Result(pog.Returned(GetAcmeAccountRow), pog.QueryError) {
  let decoder = {
    use directory_url <- decode.field(0, decode.string)
    use account_url <- decode.field(1, decode.string)
    use key_sealed <- decode.field(2, decode.bit_array)
    decode.success(GetAcmeAccountRow(directory_url:, account_url:, key_sealed:))
  }

  "select directory_url, account_url, key_sealed
from acme_accounts
where directory_url = $1;
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `get_acme_challenge` query
/// defined in `./src/control_plane/persistence/sql/get_acme_challenge.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type GetAcmeChallengeRow {
  GetAcmeChallengeRow(
    token: String,
    key_authorization: String,
    domain: String,
    expires_at: Timestamp,
  )
}

/// Runs the `get_acme_challenge` query
/// defined in `./src/control_plane/persistence/sql/get_acme_challenge.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn get_acme_challenge(
  db: pog.Connection,
  token: String,
) -> Result(pog.Returned(GetAcmeChallengeRow), pog.QueryError) {
  let decoder = {
    use token <- decode.field(0, decode.string)
    use key_authorization <- decode.field(1, decode.string)
    use domain <- decode.field(2, decode.string)
    use expires_at <- decode.field(3, pog.timestamp_decoder())
    decode.success(GetAcmeChallengeRow(
      token:,
      key_authorization:,
      domain:,
      expires_at:,
    ))
  }

  "select token, key_authorization, domain, expires_at
from acme_challenges
where token = $1 and expires_at > (now() at time zone 'utc');
"
  |> pog.query
  |> pog.parameter(pog.text(token))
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

/// A row you get from running the `get_domain` query
/// defined in `./src/control_plane/persistence/sql/get_domain.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type GetDomainRow {
  GetDomainRow(
    domain: String,
    app_id: Option(Uuid),
    kind: DomainKind,
    target_port: Int,
    status: CertStatus,
    cert_chain_pem: Option(String),
    cert_key_sealed: Option(BitArray),
    not_before: Option(Timestamp),
    not_after: Option(Timestamp),
    renew_after: Option(Timestamp),
    last_error: Option(String),
    failures: Int,
    next_attempt_at: Timestamp,
    lease_owner: Option(String),
    lease_until: Option(Timestamp),
  )
}

/// Runs the `get_domain` query
/// defined in `./src/control_plane/persistence/sql/get_domain.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn get_domain(
  db: pog.Connection,
  arg_1: String,
) -> Result(pog.Returned(GetDomainRow), pog.QueryError) {
  let decoder = {
    use domain <- decode.field(0, decode.string)
    use app_id <- decode.field(1, decode.optional(uuid_decoder()))
    use kind <- decode.field(2, domain_kind_decoder())
    use target_port <- decode.field(3, decode.int)
    use status <- decode.field(4, cert_status_decoder())
    use cert_chain_pem <- decode.field(5, decode.optional(decode.string))
    use cert_key_sealed <- decode.field(6, decode.optional(decode.bit_array))
    use not_before <- decode.field(7, decode.optional(pog.timestamp_decoder()))
    use not_after <- decode.field(8, decode.optional(pog.timestamp_decoder()))
    use renew_after <- decode.field(9, decode.optional(pog.timestamp_decoder()))
    use last_error <- decode.field(10, decode.optional(decode.string))
    use failures <- decode.field(11, decode.int)
    use next_attempt_at <- decode.field(12, pog.timestamp_decoder())
    use lease_owner <- decode.field(13, decode.optional(decode.string))
    use lease_until <- decode.field(
      14,
      decode.optional(pog.timestamp_decoder()),
    )
    decode.success(GetDomainRow(
      domain:,
      app_id:,
      kind:,
      target_port:,
      status:,
      cert_chain_pem:,
      cert_key_sealed:,
      not_before:,
      not_after:,
      renew_after:,
      last_error:,
      failures:,
      next_attempt_at:,
      lease_owner:,
      lease_until:,
    ))
  }

  "select domain, app_id, kind, target_port, status, cert_chain_pem, cert_key_sealed, not_before, not_after, renew_after, last_error, failures, next_attempt_at, lease_owner, lease_until
from domains
where domain = $1;
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `get_hot_deploy` query
/// defined in `./src/control_plane/persistence/sql/get_hot_deploy.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type GetHotDeployRow {
  GetHotDeployRow(
    id: Uuid,
    placement_id: Uuid,
    from_release_id: Uuid,
    to_release_id: Uuid,
    release_app: String,
    from_vsn: String,
    to_vsn: String,
    package_source: String,
    package_sha256: String,
    status: HotUpgradeStatus,
    reason: Option(String),
    created_at: Timestamp,
    updated_at: Timestamp,
  )
}

/// Runs the `get_hot_deploy` query
/// defined in `./src/control_plane/persistence/sql/get_hot_deploy.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn get_hot_deploy(
  db: pog.Connection,
  arg_1: Uuid,
) -> Result(pog.Returned(GetHotDeployRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, uuid_decoder())
    use placement_id <- decode.field(1, uuid_decoder())
    use from_release_id <- decode.field(2, uuid_decoder())
    use to_release_id <- decode.field(3, uuid_decoder())
    use release_app <- decode.field(4, decode.string)
    use from_vsn <- decode.field(5, decode.string)
    use to_vsn <- decode.field(6, decode.string)
    use package_source <- decode.field(7, decode.string)
    use package_sha256 <- decode.field(8, decode.string)
    use status <- decode.field(9, hot_upgrade_status_decoder())
    use reason <- decode.field(10, decode.optional(decode.string))
    use created_at <- decode.field(11, pog.timestamp_decoder())
    use updated_at <- decode.field(12, pog.timestamp_decoder())
    decode.success(GetHotDeployRow(
      id:,
      placement_id:,
      from_release_id:,
      to_release_id:,
      release_app:,
      from_vsn:,
      to_vsn:,
      package_source:,
      package_sha256:,
      status:,
      reason:,
      created_at:,
      updated_at:,
    ))
  }

  "select id, placement_id, from_release_id, to_release_id, release_app, from_vsn, to_vsn, package_source, package_sha256, status, reason, created_at, updated_at
from hot_deploys
where id = $1;
"
  |> pog.query
  |> pog.parameter(pog.text(uuid.to_string(arg_1)))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `get_instance_by_id` query
/// defined in `./src/control_plane/persistence/sql/get_instance_by_id.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type GetInstanceByIdRow {
  GetInstanceByIdRow(
    id: Uuid,
    placement_id: Uuid,
    node_id: Uuid,
    release_id: Uuid,
    status: InstanceStatus,
    started_at: Timestamp,
  )
}

/// Runs the `get_instance_by_id` query
/// defined in `./src/control_plane/persistence/sql/get_instance_by_id.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn get_instance_by_id(
  db: pog.Connection,
  arg_1: Uuid,
) -> Result(pog.Returned(GetInstanceByIdRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, uuid_decoder())
    use placement_id <- decode.field(1, uuid_decoder())
    use node_id <- decode.field(2, uuid_decoder())
    use release_id <- decode.field(3, uuid_decoder())
    use status <- decode.field(4, instance_status_decoder())
    use started_at <- decode.field(5, pog.timestamp_decoder())
    decode.success(GetInstanceByIdRow(
      id:,
      placement_id:,
      node_id:,
      release_id:,
      status:,
      started_at:,
    ))
  }

  "select id, placement_id, node_id, release_id, status, started_at
from instances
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

/// A row you get from running the `get_placement_by_id` query
/// defined in `./src/control_plane/persistence/sql/get_placement_by_id.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type GetPlacementByIdRow {
  GetPlacementByIdRow(
    id: Uuid,
    app_id: Uuid,
    region_id: Uuid,
    desired_release_id: Uuid,
    desired_replica_count: Int,
    created_at: Timestamp,
    updated_at: Timestamp,
  )
}

/// One Placement by id - how a resumed hot rollout finds the placement it
/// belongs to.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn get_placement_by_id(
  db: pog.Connection,
  arg_1: Uuid,
) -> Result(pog.Returned(GetPlacementByIdRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, uuid_decoder())
    use app_id <- decode.field(1, uuid_decoder())
    use region_id <- decode.field(2, uuid_decoder())
    use desired_release_id <- decode.field(3, uuid_decoder())
    use desired_replica_count <- decode.field(4, decode.int)
    use created_at <- decode.field(5, pog.timestamp_decoder())
    use updated_at <- decode.field(6, pog.timestamp_decoder())
    decode.success(GetPlacementByIdRow(
      id:,
      app_id:,
      region_id:,
      desired_release_id:,
      desired_replica_count:,
      created_at:,
      updated_at:,
    ))
  }

  "-- One Placement by id - how a resumed hot rollout finds the placement it
-- belongs to.
select id, app_id, region_id, desired_release_id, desired_replica_count, created_at, updated_at
from placements
where id = $1;
"
  |> pog.query
  |> pog.parameter(pog.text(uuid.to_string(arg_1)))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `get_placement_for_app_region` query
/// defined in `./src/control_plane/persistence/sql/get_placement_for_app_region.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type GetPlacementForAppRegionRow {
  GetPlacementForAppRegionRow(
    id: Uuid,
    app_id: Uuid,
    region_id: Uuid,
    desired_release_id: Uuid,
    desired_replica_count: Int,
    created_at: Timestamp,
    updated_at: Timestamp,
  )
}

/// The one Placement (if any) an app has in a given region - looked up
/// before a cold deploy decides whether it's creating a placement's
/// first instances or replacing an already-running release.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn get_placement_for_app_region(
  db: pog.Connection,
  app_id: Uuid,
  arg_2: Uuid,
) -> Result(pog.Returned(GetPlacementForAppRegionRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, uuid_decoder())
    use app_id <- decode.field(1, uuid_decoder())
    use region_id <- decode.field(2, uuid_decoder())
    use desired_release_id <- decode.field(3, uuid_decoder())
    use desired_replica_count <- decode.field(4, decode.int)
    use created_at <- decode.field(5, pog.timestamp_decoder())
    use updated_at <- decode.field(6, pog.timestamp_decoder())
    decode.success(GetPlacementForAppRegionRow(
      id:,
      app_id:,
      region_id:,
      desired_release_id:,
      desired_replica_count:,
      created_at:,
      updated_at:,
    ))
  }

  "-- The one Placement (if any) an app has in a given region - looked up
-- before a cold deploy decides whether it's creating a placement's
-- first instances or replacing an already-running release.
select id, app_id, region_id, desired_release_id, desired_replica_count, created_at, updated_at
from placements
where app_id = $1 and region_id = $2;
"
  |> pog.query
  |> pog.parameter(pog.text(uuid.to_string(app_id)))
  |> pog.parameter(pog.text(uuid.to_string(arg_2)))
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

/// A row you get from running the `get_release_image` query
/// defined in `./src/control_plane/persistence/sql/get_release_image.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type GetReleaseImageRow {
  GetReleaseImageRow(
    release_id: Uuid,
    rootfs_source: String,
    rootfs_sha256: String,
    created_at: Timestamp,
  )
}

/// The rootfs image a release boots from, if one has been built.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn get_release_image(
  db: pog.Connection,
  arg_1: Uuid,
) -> Result(pog.Returned(GetReleaseImageRow), pog.QueryError) {
  let decoder = {
    use release_id <- decode.field(0, uuid_decoder())
    use rootfs_source <- decode.field(1, decode.string)
    use rootfs_sha256 <- decode.field(2, decode.string)
    use created_at <- decode.field(3, pog.timestamp_decoder())
    decode.success(GetReleaseImageRow(
      release_id:,
      rootfs_source:,
      rootfs_sha256:,
      created_at:,
    ))
  }

  "-- The rootfs image a release boots from, if one has been built.
select release_id, rootfs_source, rootfs_sha256, created_at
from release_images
where release_id = $1;
"
  |> pog.query
  |> pog.parameter(pog.text(uuid.to_string(arg_1)))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `list_active_hot_deploys` query
/// defined in `./src/control_plane/persistence/sql/list_active_hot_deploys.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type ListActiveHotDeploysRow {
  ListActiveHotDeploysRow(
    id: Uuid,
    placement_id: Uuid,
    from_release_id: Uuid,
    to_release_id: Uuid,
    release_app: String,
    from_vsn: String,
    to_vsn: String,
    package_source: String,
    package_sha256: String,
    status: HotUpgradeStatus,
    reason: Option(String),
    created_at: Timestamp,
    updated_at: Timestamp,
  )
}

/// Rollouts a control-plane restart left mid-way, to resume.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn list_active_hot_deploys(
  db: pog.Connection,
) -> Result(pog.Returned(ListActiveHotDeploysRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, uuid_decoder())
    use placement_id <- decode.field(1, uuid_decoder())
    use from_release_id <- decode.field(2, uuid_decoder())
    use to_release_id <- decode.field(3, uuid_decoder())
    use release_app <- decode.field(4, decode.string)
    use from_vsn <- decode.field(5, decode.string)
    use to_vsn <- decode.field(6, decode.string)
    use package_source <- decode.field(7, decode.string)
    use package_sha256 <- decode.field(8, decode.string)
    use status <- decode.field(9, hot_upgrade_status_decoder())
    use reason <- decode.field(10, decode.optional(decode.string))
    use created_at <- decode.field(11, pog.timestamp_decoder())
    use updated_at <- decode.field(12, pog.timestamp_decoder())
    decode.success(ListActiveHotDeploysRow(
      id:,
      placement_id:,
      from_release_id:,
      to_release_id:,
      release_app:,
      from_vsn:,
      to_vsn:,
      package_source:,
      package_sha256:,
      status:,
      reason:,
      created_at:,
      updated_at:,
    ))
  }

  "-- Rollouts a control-plane restart left mid-way, to resume.
select id, placement_id, from_release_id, to_release_id, release_app, from_vsn, to_vsn, package_source, package_sha256, status, reason, created_at, updated_at
from hot_deploys
where status in ('upgrading', 'soaking', 'rolling_back')
order by created_at asc;
"
  |> pog.query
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

/// A row you get from running the `list_domains` query
/// defined in `./src/control_plane/persistence/sql/list_domains.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type ListDomainsRow {
  ListDomainsRow(
    domain: String,
    app_id: Option(Uuid),
    kind: DomainKind,
    target_port: Int,
    status: CertStatus,
    cert_chain_pem: Option(String),
    cert_key_sealed: Option(BitArray),
    not_before: Option(Timestamp),
    not_after: Option(Timestamp),
    renew_after: Option(Timestamp),
    last_error: Option(String),
    failures: Int,
    next_attempt_at: Timestamp,
    lease_owner: Option(String),
    lease_until: Option(Timestamp),
  )
}

/// Every attached domain, for the renewal scheduler to pick from.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn list_domains(
  db: pog.Connection,
) -> Result(pog.Returned(ListDomainsRow), pog.QueryError) {
  let decoder = {
    use domain <- decode.field(0, decode.string)
    use app_id <- decode.field(1, decode.optional(uuid_decoder()))
    use kind <- decode.field(2, domain_kind_decoder())
    use target_port <- decode.field(3, decode.int)
    use status <- decode.field(4, cert_status_decoder())
    use cert_chain_pem <- decode.field(5, decode.optional(decode.string))
    use cert_key_sealed <- decode.field(6, decode.optional(decode.bit_array))
    use not_before <- decode.field(7, decode.optional(pog.timestamp_decoder()))
    use not_after <- decode.field(8, decode.optional(pog.timestamp_decoder()))
    use renew_after <- decode.field(9, decode.optional(pog.timestamp_decoder()))
    use last_error <- decode.field(10, decode.optional(decode.string))
    use failures <- decode.field(11, decode.int)
    use next_attempt_at <- decode.field(12, pog.timestamp_decoder())
    use lease_owner <- decode.field(13, decode.optional(decode.string))
    use lease_until <- decode.field(
      14,
      decode.optional(pog.timestamp_decoder()),
    )
    decode.success(ListDomainsRow(
      domain:,
      app_id:,
      kind:,
      target_port:,
      status:,
      cert_chain_pem:,
      cert_key_sealed:,
      not_before:,
      not_after:,
      renew_after:,
      last_error:,
      failures:,
      next_attempt_at:,
      lease_owner:,
      lease_until:,
    ))
  }

  "-- Every attached domain, for the renewal scheduler to pick from.
select domain, app_id, kind, target_port, status, cert_chain_pem, cert_key_sealed, not_before, not_after, renew_after, last_error, failures, next_attempt_at, lease_owner, lease_until
from domains
order by domain;
"
  |> pog.query
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `list_hot_upgrade_attempts_for_deploy` query
/// defined in `./src/control_plane/persistence/sql/list_hot_upgrade_attempts_for_deploy.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type ListHotUpgradeAttemptsForDeployRow {
  ListHotUpgradeAttemptsForDeployRow(
    id: Uuid,
    instance_id: Uuid,
    from_release_id: Uuid,
    to_release_id: Uuid,
    status: HotUpgradeStatus,
    detail: Option(String),
    created_at: Timestamp,
    updated_at: Timestamp,
  )
}

/// One rollout's per-instance attempts, in the order they started.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn list_hot_upgrade_attempts_for_deploy(
  db: pog.Connection,
  hot_deploy_id: Uuid,
) -> Result(pog.Returned(ListHotUpgradeAttemptsForDeployRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, uuid_decoder())
    use instance_id <- decode.field(1, uuid_decoder())
    use from_release_id <- decode.field(2, uuid_decoder())
    use to_release_id <- decode.field(3, uuid_decoder())
    use status <- decode.field(4, hot_upgrade_status_decoder())
    use detail <- decode.field(5, decode.optional(decode.string))
    use created_at <- decode.field(6, pog.timestamp_decoder())
    use updated_at <- decode.field(7, pog.timestamp_decoder())
    decode.success(ListHotUpgradeAttemptsForDeployRow(
      id:,
      instance_id:,
      from_release_id:,
      to_release_id:,
      status:,
      detail:,
      created_at:,
      updated_at:,
    ))
  }

  "-- One rollout's per-instance attempts, in the order they started.
select id, instance_id, from_release_id, to_release_id, status, detail, created_at, updated_at
from hot_upgrade_attempts
where hot_deploy_id = $1
order by created_at asc, id asc;
"
  |> pog.query
  |> pog.parameter(pog.text(uuid.to_string(hot_deploy_id)))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `list_hot_upgrade_attempts_for_instance` query
/// defined in `./src/control_plane/persistence/sql/list_hot_upgrade_attempts_for_instance.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type ListHotUpgradeAttemptsForInstanceRow {
  ListHotUpgradeAttemptsForInstanceRow(
    id: Uuid,
    instance_id: Uuid,
    from_release_id: Uuid,
    to_release_id: Uuid,
    status: HotUpgradeStatus,
    detail: Option(String),
    created_at: Timestamp,
    updated_at: Timestamp,
  )
}

/// Every hot-upgrade attempt ever recorded for one instance, most
/// recent first - a failed attempt followed by a retry (or a cold-
/// deploy fallback) both leave their own row rather than overwriting
/// what happened before (see the migration's own comment).
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn list_hot_upgrade_attempts_for_instance(
  db: pog.Connection,
  instance_id: Uuid,
) -> Result(pog.Returned(ListHotUpgradeAttemptsForInstanceRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, uuid_decoder())
    use instance_id <- decode.field(1, uuid_decoder())
    use from_release_id <- decode.field(2, uuid_decoder())
    use to_release_id <- decode.field(3, uuid_decoder())
    use status <- decode.field(4, hot_upgrade_status_decoder())
    use detail <- decode.field(5, decode.optional(decode.string))
    use created_at <- decode.field(6, pog.timestamp_decoder())
    use updated_at <- decode.field(7, pog.timestamp_decoder())
    decode.success(ListHotUpgradeAttemptsForInstanceRow(
      id:,
      instance_id:,
      from_release_id:,
      to_release_id:,
      status:,
      detail:,
      created_at:,
      updated_at:,
    ))
  }

  "-- Every hot-upgrade attempt ever recorded for one instance, most
-- recent first - a failed attempt followed by a retry (or a cold-
-- deploy fallback) both leave their own row rather than overwriting
-- what happened before (see the migration's own comment).
select id, instance_id, from_release_id, to_release_id, status, detail, created_at, updated_at
from hot_upgrade_attempts
where instance_id = $1
order by created_at desc;
"
  |> pog.query
  |> pog.parameter(pog.text(uuid.to_string(instance_id)))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `list_hot_upgrade_events_for_attempt` query
/// defined in `./src/control_plane/persistence/sql/list_hot_upgrade_events_for_attempt.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type ListHotUpgradeEventsForAttemptRow {
  ListHotUpgradeEventsForAttemptRow(
    id: Uuid,
    attempt_id: Uuid,
    seq: Int,
    phase: String,
    detail: String,
    created_at: Timestamp,
  )
}

/// One attempt's full event log, in the order the steps happened.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn list_hot_upgrade_events_for_attempt(
  db: pog.Connection,
  attempt_id: Uuid,
) -> Result(pog.Returned(ListHotUpgradeEventsForAttemptRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, uuid_decoder())
    use attempt_id <- decode.field(1, uuid_decoder())
    use seq <- decode.field(2, decode.int)
    use phase <- decode.field(3, decode.string)
    use detail <- decode.field(4, decode.string)
    use created_at <- decode.field(5, pog.timestamp_decoder())
    decode.success(ListHotUpgradeEventsForAttemptRow(
      id:,
      attempt_id:,
      seq:,
      phase:,
      detail:,
      created_at:,
    ))
  }

  "-- One attempt's full event log, in the order the steps happened.
select id, attempt_id, seq, phase, detail, created_at
from hot_upgrade_events
where attempt_id = $1
order by seq asc;
"
  |> pog.query
  |> pog.parameter(pog.text(uuid.to_string(attempt_id)))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `list_instances_for_placement` query
/// defined in `./src/control_plane/persistence/sql/list_instances_for_placement.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type ListInstancesForPlacementRow {
  ListInstancesForPlacementRow(
    id: Uuid,
    placement_id: Uuid,
    node_id: Uuid,
    release_id: Uuid,
    status: InstanceStatus,
    started_at: Timestamp,
  )
}

/// Every instance ever created under a placement, newest first - what
/// a cold deploy's cutover step scans to find previously-`running`
/// instances to drain once the new one takes over.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn list_instances_for_placement(
  db: pog.Connection,
  placement_id: Uuid,
) -> Result(pog.Returned(ListInstancesForPlacementRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, uuid_decoder())
    use placement_id <- decode.field(1, uuid_decoder())
    use node_id <- decode.field(2, uuid_decoder())
    use release_id <- decode.field(3, uuid_decoder())
    use status <- decode.field(4, instance_status_decoder())
    use started_at <- decode.field(5, pog.timestamp_decoder())
    decode.success(ListInstancesForPlacementRow(
      id:,
      placement_id:,
      node_id:,
      release_id:,
      status:,
      started_at:,
    ))
  }

  "-- Every instance ever created under a placement, newest first - what
-- a cold deploy's cutover step scans to find previously-`running`
-- instances to drain once the new one takes over.
select id, placement_id, node_id, release_id, status, started_at
from instances
where placement_id = $1
order by started_at desc;
"
  |> pog.query
  |> pog.parameter(pog.text(uuid.to_string(placement_id)))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `list_live_acme_challenges` query
/// defined in `./src/control_plane/persistence/sql/list_live_acme_challenges.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type ListLiveAcmeChallengesRow {
  ListLiveAcmeChallengesRow(
    token: String,
    key_authorization: String,
    domain: String,
    expires_at: Timestamp,
  )
}

/// Challenges still being validated, for an edge node that just subscribed.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn list_live_acme_challenges(
  db: pog.Connection,
) -> Result(pog.Returned(ListLiveAcmeChallengesRow), pog.QueryError) {
  let decoder = {
    use token <- decode.field(0, decode.string)
    use key_authorization <- decode.field(1, decode.string)
    use domain <- decode.field(2, decode.string)
    use expires_at <- decode.field(3, pog.timestamp_decoder())
    decode.success(ListLiveAcmeChallengesRow(
      token:,
      key_authorization:,
      domain:,
      expires_at:,
    ))
  }

  "-- Challenges still being validated, for an edge node that just subscribed.
select token, key_authorization, domain, expires_at
from acme_challenges
where expires_at > (now() at time zone 'utc');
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

/// A row you get from running the `list_observable_instances` query
/// defined in `./src/control_plane/persistence/sql/list_observable_instances.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type ListObservableInstancesRow {
  ListObservableInstancesRow(instance_id: Uuid, node_id: Uuid, mesh_ip: String)
}

/// The instances whose runtime health is worth sampling: every one that is
/// running or draining (a starting one has no BEAM to ask yet), with the node
/// it runs on and that node's mesh address - where its node-agent listens.
/// Nodes that are unreachable are left out: asking them would only time out.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn list_observable_instances(
  db: pog.Connection,
) -> Result(pog.Returned(ListObservableInstancesRow), pog.QueryError) {
  let decoder = {
    use instance_id <- decode.field(0, uuid_decoder())
    use node_id <- decode.field(1, uuid_decoder())
    use mesh_ip <- decode.field(2, decode.string)
    decode.success(ListObservableInstancesRow(instance_id:, node_id:, mesh_ip:))
  }

  "-- The instances whose runtime health is worth sampling: every one that is
-- running or draining (a starting one has no BEAM to ask yet), with the node
-- it runs on and that node's mesh address - where its node-agent listens.
-- Nodes that are unreachable are left out: asking them would only time out.
select i.id as instance_id, i.node_id, n.mesh_ip
from instances i
join nodes n on n.id = i.node_id
where i.status in ('running', 'draining')
  and n.health_status <> 'unreachable'
  and n.decommissioned_at is null
order by i.started_at, i.id;
"
  |> pog.query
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

/// A row you get from running the `list_routable_domains` query
/// defined in `./src/control_plane/persistence/sql/list_routable_domains.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type ListRoutableDomainsRow {
  ListRoutableDomainsRow(domain: String, app_id: Option(Uuid), target_port: Int)
}

/// The hosts the edge routes: every custom domain attached to an app, with the
/// port the app listens on (the platform wildcard has no app and no route).
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn list_routable_domains(
  db: pog.Connection,
) -> Result(pog.Returned(ListRoutableDomainsRow), pog.QueryError) {
  let decoder = {
    use domain <- decode.field(0, decode.string)
    use app_id <- decode.field(1, decode.optional(uuid_decoder()))
    use target_port <- decode.field(2, decode.int)
    decode.success(ListRoutableDomainsRow(domain:, app_id:, target_port:))
  }

  "-- The hosts the edge routes: every custom domain attached to an app, with the
-- port the app listens on (the platform wildcard has no app and no route).
select domain, app_id, target_port
from domains
where kind = 'custom' and app_id is not null
order by domain;
"
  |> pog.query
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `list_routable_instances` query
/// defined in `./src/control_plane/persistence/sql/list_routable_instances.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type ListRoutableInstancesRow {
  ListRoutableInstancesRow(
    app_id: Uuid,
    instance_id: Uuid,
    node_id: Uuid,
    mesh_ip: String,
    status: InstanceStatus,
    release_version: Int,
    node_health: NodeHealthStatus,
    node_decommissioned_at: Option(Timestamp),
  )
}

/// The instances the edge may route to or must keep track of: every instance
/// that is starting, running or draining, of an app that has a domain, with
/// the node it runs on (and that node's health) and the version of the release
/// it runs. Oldest first,
/// so the order of an app's targets is stable.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn list_routable_instances(
  db: pog.Connection,
) -> Result(pog.Returned(ListRoutableInstancesRow), pog.QueryError) {
  let decoder = {
    use app_id <- decode.field(0, uuid_decoder())
    use instance_id <- decode.field(1, uuid_decoder())
    use node_id <- decode.field(2, uuid_decoder())
    use mesh_ip <- decode.field(3, decode.string)
    use status <- decode.field(4, instance_status_decoder())
    use release_version <- decode.field(5, decode.int)
    use node_health <- decode.field(6, node_health_status_decoder())
    use node_decommissioned_at <- decode.field(
      7,
      decode.optional(pog.timestamp_decoder()),
    )
    decode.success(ListRoutableInstancesRow(
      app_id:,
      instance_id:,
      node_id:,
      mesh_ip:,
      status:,
      release_version:,
      node_health:,
      node_decommissioned_at:,
    ))
  }

  "-- The instances the edge may route to or must keep track of: every instance
-- that is starting, running or draining, of an app that has a domain, with
-- the node it runs on (and that node's health) and the version of the release
-- it runs. Oldest first,
-- so the order of an app's targets is stable.
select p.app_id, i.id as instance_id, i.node_id, n.mesh_ip, i.status,
       r.version as release_version, n.health_status as node_health,
       n.decommissioned_at as node_decommissioned_at
from instances i
join placements p on p.id = i.placement_id
join nodes n on n.id = i.node_id
join releases r on r.id = i.release_id
where i.status in ('starting', 'running', 'draining')
  and p.app_id in (
    select app_id from domains where kind = 'custom' and app_id is not null
  )
order by i.started_at, i.id;
"
  |> pog.query
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `observe_fleet_latest` query
/// defined in `./src/control_plane/persistence/sql/observe_fleet_latest.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type ObserveFleetLatestRow {
  ObserveFleetLatestRow(
    vm_id: String,
    boot_ms: Int,
    seq: Int,
    taken_at_ms: Int,
    memory_total: Option(Int),
    memory_processes: Option(Int),
    memory_binary: Option(Int),
    memory_ets: Option(Int),
    process_count: Option(Int),
    run_queue: Option(Int),
    port_count: Option(Int),
    reductions_delta: Option(Int),
    max_message_queue_len: Option(Int),
    scan_us: Option(Int),
    interval_ms_effective: Option(Int),
    dropped_total: Option(Int),
    skipped_ticks_total: Option(Int),
  )
}

/// The newest sample of every VM that has sampled since `$1` (unix ms): the
/// fleet overview. A VM that has gone quiet drops out of it.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn observe_fleet_latest(
  db: pog.Connection,
  arg_1: Int,
) -> Result(pog.Returned(ObserveFleetLatestRow), pog.QueryError) {
  let decoder = {
    use vm_id <- decode.field(0, decode.string)
    use boot_ms <- decode.field(1, decode.int)
    use seq <- decode.field(2, decode.int)
    use taken_at_ms <- decode.field(3, decode.int)
    use memory_total <- decode.field(4, decode.optional(decode.int))
    use memory_processes <- decode.field(5, decode.optional(decode.int))
    use memory_binary <- decode.field(6, decode.optional(decode.int))
    use memory_ets <- decode.field(7, decode.optional(decode.int))
    use process_count <- decode.field(8, decode.optional(decode.int))
    use run_queue <- decode.field(9, decode.optional(decode.int))
    use port_count <- decode.field(10, decode.optional(decode.int))
    use reductions_delta <- decode.field(11, decode.optional(decode.int))
    use max_message_queue_len <- decode.field(12, decode.optional(decode.int))
    use scan_us <- decode.field(13, decode.optional(decode.int))
    use interval_ms_effective <- decode.field(14, decode.optional(decode.int))
    use dropped_total <- decode.field(15, decode.optional(decode.int))
    use skipped_ticks_total <- decode.field(16, decode.optional(decode.int))
    decode.success(ObserveFleetLatestRow(
      vm_id:,
      boot_ms:,
      seq:,
      taken_at_ms:,
      memory_total:,
      memory_processes:,
      memory_binary:,
      memory_ets:,
      process_count:,
      run_queue:,
      port_count:,
      reductions_delta:,
      max_message_queue_len:,
      scan_us:,
      interval_ms_effective:,
      dropped_total:,
      skipped_ticks_total:,
    ))
  }

  "-- The newest sample of every VM that has sampled since `$1` (unix ms): the
-- fleet overview. A VM that has gone quiet drops out of it.
select distinct on (vm_id)
  vm_id,
  boot_ms,
  seq,
  (extract(epoch from taken_at) * 1000)::bigint as taken_at_ms,
  memory_total,
  memory_processes,
  memory_binary,
  memory_ets,
  process_count,
  run_queue,
  port_count,
  reductions_delta,
  max_message_queue_len,
  scan_us,
  interval_ms_effective,
  dropped_total,
  skipped_ticks_total
from observe_samples
where taken_at >= timestamp 'epoch' + $1::bigint * interval '1 millisecond'
order by vm_id, taken_at desc;
"
  |> pog.query
  |> pog.parameter(pog.int(arg_1))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `observe_latest_body` query
/// defined in `./src/control_plane/persistence/sql/observe_latest_body.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type ObserveLatestBodyRow {
  ObserveLatestBodyRow(body: String)
}

/// The newest snapshot body of one VM as JSON text, if it has one.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn observe_latest_body(
  db: pog.Connection,
  vm_id: String,
) -> Result(pog.Returned(ObserveLatestBodyRow), pog.QueryError) {
  let decoder = {
    use body <- decode.field(0, decode.string)
    decode.success(ObserveLatestBodyRow(body:))
  }

  "-- The newest snapshot body of one VM as JSON text, if it has one.
select body::text as body
from observe_snapshots
where vm_id = $1
order by boot_ms desc, seq desc
limit 1;
"
  |> pog.query
  |> pog.parameter(pog.text(vm_id))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Deletes the rollups of periods that began before `$1` (unix ms): the same
/// horizon as the samples they summarise.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn observe_prune_rollups(
  db: pog.Connection,
  arg_1: Int,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Deletes the rollups of periods that began before `$1` (unix ms): the same
-- horizon as the samples they summarise.
delete from observe_rollups
where bucket < timestamp 'epoch' + $1::bigint * interval '1 millisecond';
"
  |> pog.query
  |> pog.parameter(pog.int(arg_1))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Deletes the samples taken before `$1` (unix ms): the retention horizon.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn observe_prune_samples(
  db: pog.Connection,
  arg_1: Int,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Deletes the samples taken before `$1` (unix ms): the retention horizon.
delete from observe_samples
where taken_at < timestamp 'epoch' + $1::bigint * interval '1 millisecond';
"
  |> pog.query
  |> pog.parameter(pog.int(arg_1))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Deletes the snapshot bodies taken before `$1` (unix ms): the retention
/// horizon for bodies, which is shorter than for samples.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn observe_prune_snapshots(
  db: pog.Connection,
  arg_1: Int,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Deletes the snapshot bodies taken before `$1` (unix ms): the retention
-- horizon for bodies, which is shorter than for samples.
delete from observe_snapshots
where taken_at < timestamp 'epoch' + $1::bigint * interval '1 millisecond';
"
  |> pog.query
  |> pog.parameter(pog.int(arg_1))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `observe_series` query
/// defined in `./src/control_plane/persistence/sql/observe_series.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type ObserveSeriesRow {
  ObserveSeriesRow(
    bucket_ms: Int,
    samples: Int,
    memory_total_avg: Option(Float),
    memory_total_max: Option(Int),
    memory_processes_avg: Option(Float),
    memory_processes_max: Option(Int),
    memory_binary_avg: Option(Float),
    memory_binary_max: Option(Int),
    memory_ets_avg: Option(Float),
    memory_ets_max: Option(Int),
    process_count_avg: Option(Float),
    process_count_max: Option(Int),
    run_queue_avg: Option(Float),
    run_queue_max: Option(Int),
    port_count_avg: Option(Float),
    port_count_max: Option(Int),
    reductions_delta_avg: Option(Float),
    reductions_delta_max: Option(Int),
    max_message_queue_len_avg: Option(Float),
    max_message_queue_len_max: Option(Int),
    scan_us_avg: Option(Float),
    scan_us_max: Option(Int),
    interval_ms_effective_avg: Option(Float),
    interval_ms_effective_max: Option(Int),
    dropped_total_avg: Option(Float),
    dropped_total_max: Option(Int),
    skipped_ticks_total_avg: Option(Float),
    skipped_ticks_total_max: Option(Int),
  )
}

/// One VM's samples in `[$3, $4)` (unix ms), grouped into buckets `$2` ms
/// wide, each metric as its average and its maximum over the bucket. Buckets
/// are aligned to the epoch, so two requests with the same step line up.
/// Only buckets that have samples come back; the caller fills in the rest.
///
/// `$5` is the rollup period to read whole periods from (60000, 600000 or
/// 3600000; see the observe_rollups migration), or 0 to read raw samples
/// only. It must divide `$2`, so every period falls in exactly one bucket. The
/// periods that lie wholly inside the window come from `observe_rollups`; the
/// partial ones at either end come from `observe_samples`. The averages are
/// sum / count in both cases, so the answer is the same whichever period is
/// used.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn observe_series(
  db: pog.Connection,
  r_vm_id: String,
  arg_2: Int,
  arg_3: Int,
  arg_4: Int,
  arg_5: Int,
) -> Result(pog.Returned(ObserveSeriesRow), pog.QueryError) {
  let decoder = {
    use bucket_ms <- decode.field(0, decode.int)
    use samples <- decode.field(1, decode.int)
    use memory_total_avg <- decode.field(2, decode.optional(decode.float))
    use memory_total_max <- decode.field(3, decode.optional(decode.int))
    use memory_processes_avg <- decode.field(4, decode.optional(decode.float))
    use memory_processes_max <- decode.field(5, decode.optional(decode.int))
    use memory_binary_avg <- decode.field(6, decode.optional(decode.float))
    use memory_binary_max <- decode.field(7, decode.optional(decode.int))
    use memory_ets_avg <- decode.field(8, decode.optional(decode.float))
    use memory_ets_max <- decode.field(9, decode.optional(decode.int))
    use process_count_avg <- decode.field(10, decode.optional(decode.float))
    use process_count_max <- decode.field(11, decode.optional(decode.int))
    use run_queue_avg <- decode.field(12, decode.optional(decode.float))
    use run_queue_max <- decode.field(13, decode.optional(decode.int))
    use port_count_avg <- decode.field(14, decode.optional(decode.float))
    use port_count_max <- decode.field(15, decode.optional(decode.int))
    use reductions_delta_avg <- decode.field(16, decode.optional(decode.float))
    use reductions_delta_max <- decode.field(17, decode.optional(decode.int))
    use max_message_queue_len_avg <- decode.field(
      18,
      decode.optional(decode.float),
    )
    use max_message_queue_len_max <- decode.field(
      19,
      decode.optional(decode.int),
    )
    use scan_us_avg <- decode.field(20, decode.optional(decode.float))
    use scan_us_max <- decode.field(21, decode.optional(decode.int))
    use interval_ms_effective_avg <- decode.field(
      22,
      decode.optional(decode.float),
    )
    use interval_ms_effective_max <- decode.field(
      23,
      decode.optional(decode.int),
    )
    use dropped_total_avg <- decode.field(24, decode.optional(decode.float))
    use dropped_total_max <- decode.field(25, decode.optional(decode.int))
    use skipped_ticks_total_avg <- decode.field(
      26,
      decode.optional(decode.float),
    )
    use skipped_ticks_total_max <- decode.field(27, decode.optional(decode.int))
    decode.success(ObserveSeriesRow(
      bucket_ms:,
      samples:,
      memory_total_avg:,
      memory_total_max:,
      memory_processes_avg:,
      memory_processes_max:,
      memory_binary_avg:,
      memory_binary_max:,
      memory_ets_avg:,
      memory_ets_max:,
      process_count_avg:,
      process_count_max:,
      run_queue_avg:,
      run_queue_max:,
      port_count_avg:,
      port_count_max:,
      reductions_delta_avg:,
      reductions_delta_max:,
      max_message_queue_len_avg:,
      max_message_queue_len_max:,
      scan_us_avg:,
      scan_us_max:,
      interval_ms_effective_avg:,
      interval_ms_effective_max:,
      dropped_total_avg:,
      dropped_total_max:,
      skipped_ticks_total_avg:,
      skipped_ticks_total_max:,
    ))
  }

  "-- One VM's samples in `[$3, $4)` (unix ms), grouped into buckets `$2` ms
-- wide, each metric as its average and its maximum over the bucket. Buckets
-- are aligned to the epoch, so two requests with the same step line up.
-- Only buckets that have samples come back; the caller fills in the rest.
--
-- `$5` is the rollup period to read whole periods from (60000, 600000 or
-- 3600000; see the observe_rollups migration), or 0 to read raw samples
-- only. It must divide `$2`, so every period falls in exactly one bucket. The
-- periods that lie wholly inside the window come from `observe_rollups`; the
-- partial ones at either end come from `observe_samples`. The averages are
-- sum / count in both cases, so the answer is the same whichever period is
-- used.
with bounds as (
  select
    timestamp 'epoch' + $3::bigint * interval '1 millisecond' as window_from,
    timestamp 'epoch' + $4::bigint * interval '1 millisecond' as window_to,
    case when $5::bigint > 0
      then timestamp 'epoch' + (($3::bigint + $5::bigint - 1) / $5::bigint) * $5::bigint * interval '1 millisecond'
      else timestamp 'epoch' + $4::bigint * interval '1 millisecond'
    end as whole_from,
    case when $5::bigint > 0
      then timestamp 'epoch' + ($4::bigint / $5::bigint) * $5::bigint * interval '1 millisecond'
      else timestamp 'epoch' + $4::bigint * interval '1 millisecond'
    end as whole_to
),
-- The rest of the window, read from the samples: before the first whole
-- period, and after the last (all of it when there is no whole period). Two
-- plain ranges, so each is an index-only scan of `observe_samples_by_vm_time`.
ranges as (
  select b.window_from as lo, least(b.whole_from, b.window_to) as hi
  from bounds as b
  union all
  select greatest(b.whole_to, b.whole_from), b.window_to
  from bounds as b
),
parts as (
  -- Whole periods, from the rollups.
  select
    r.bucket as at,
    r.samples,
    r.memory_total_sum, r.memory_total_n, r.memory_total_max,
    r.memory_processes_sum, r.memory_processes_n, r.memory_processes_max,
    r.memory_binary_sum, r.memory_binary_n, r.memory_binary_max,
    r.memory_ets_sum, r.memory_ets_n, r.memory_ets_max,
    r.process_count_sum, r.process_count_n, r.process_count_max,
    r.run_queue_sum, r.run_queue_n, r.run_queue_max,
    r.port_count_sum, r.port_count_n, r.port_count_max,
    r.reductions_delta_sum, r.reductions_delta_n, r.reductions_delta_max,
    r.max_message_queue_len_sum, r.max_message_queue_len_n, r.max_message_queue_len_max,
    r.scan_us_sum, r.scan_us_n, r.scan_us_max,
    r.interval_ms_effective_sum, r.interval_ms_effective_n, r.interval_ms_effective_max,
    r.dropped_total_sum, r.dropped_total_n, r.dropped_total_max,
    r.skipped_ticks_total_sum, r.skipped_ticks_total_n, r.skipped_ticks_total_max
  from observe_rollups as r
  cross join bounds as b
  where r.vm_id = $1
    and r.period_ms = $5::bigint
    and r.bucket >= b.whole_from
    and r.bucket < b.whole_to
  union all
  select
    s.taken_at,
    1,
    s.memory_total, (s.memory_total is not null)::int, s.memory_total,
    s.memory_processes, (s.memory_processes is not null)::int, s.memory_processes,
    s.memory_binary, (s.memory_binary is not null)::int, s.memory_binary,
    s.memory_ets, (s.memory_ets is not null)::int, s.memory_ets,
    s.process_count, (s.process_count is not null)::int, s.process_count,
    s.run_queue, (s.run_queue is not null)::int, s.run_queue,
    s.port_count, (s.port_count is not null)::int, s.port_count,
    s.reductions_delta, (s.reductions_delta is not null)::int, s.reductions_delta,
    s.max_message_queue_len, (s.max_message_queue_len is not null)::int, s.max_message_queue_len,
    s.scan_us, (s.scan_us is not null)::int, s.scan_us,
    s.interval_ms_effective, (s.interval_ms_effective is not null)::int, s.interval_ms_effective,
    s.dropped_total, (s.dropped_total is not null)::int, s.dropped_total,
    s.skipped_ticks_total, (s.skipped_ticks_total is not null)::int, s.skipped_ticks_total
  from ranges as g
  join observe_samples as s
    on s.vm_id = $1
    and s.taken_at >= g.lo
    and s.taken_at < g.hi
)
select
  (extract(epoch from date_bin($2::bigint * interval '1 millisecond', at, timestamp 'epoch')) * 1000)::bigint as bucket_ms,
  sum(samples)::bigint as samples,
  (sum(memory_total_sum)::numeric / nullif(sum(memory_total_n), 0))::float8 as \"memory_total_avg?\",
  max(memory_total_max) as \"memory_total_max?\",
  (sum(memory_processes_sum)::numeric / nullif(sum(memory_processes_n), 0))::float8 as \"memory_processes_avg?\",
  max(memory_processes_max) as \"memory_processes_max?\",
  (sum(memory_binary_sum)::numeric / nullif(sum(memory_binary_n), 0))::float8 as \"memory_binary_avg?\",
  max(memory_binary_max) as \"memory_binary_max?\",
  (sum(memory_ets_sum)::numeric / nullif(sum(memory_ets_n), 0))::float8 as \"memory_ets_avg?\",
  max(memory_ets_max) as \"memory_ets_max?\",
  (sum(process_count_sum)::numeric / nullif(sum(process_count_n), 0))::float8 as \"process_count_avg?\",
  max(process_count_max) as \"process_count_max?\",
  (sum(run_queue_sum)::numeric / nullif(sum(run_queue_n), 0))::float8 as \"run_queue_avg?\",
  max(run_queue_max) as \"run_queue_max?\",
  (sum(port_count_sum)::numeric / nullif(sum(port_count_n), 0))::float8 as \"port_count_avg?\",
  max(port_count_max) as \"port_count_max?\",
  (sum(reductions_delta_sum)::numeric / nullif(sum(reductions_delta_n), 0))::float8 as \"reductions_delta_avg?\",
  max(reductions_delta_max) as \"reductions_delta_max?\",
  (sum(max_message_queue_len_sum)::numeric / nullif(sum(max_message_queue_len_n), 0))::float8 as \"max_message_queue_len_avg?\",
  max(max_message_queue_len_max) as \"max_message_queue_len_max?\",
  (sum(scan_us_sum)::numeric / nullif(sum(scan_us_n), 0))::float8 as \"scan_us_avg?\",
  max(scan_us_max) as \"scan_us_max?\",
  (sum(interval_ms_effective_sum)::numeric / nullif(sum(interval_ms_effective_n), 0))::float8 as \"interval_ms_effective_avg?\",
  max(interval_ms_effective_max) as \"interval_ms_effective_max?\",
  (sum(dropped_total_sum)::numeric / nullif(sum(dropped_total_n), 0))::float8 as \"dropped_total_avg?\",
  max(dropped_total_max) as \"dropped_total_max?\",
  (sum(skipped_ticks_total_sum)::numeric / nullif(sum(skipped_ticks_total_n), 0))::float8 as \"skipped_ticks_total_avg?\",
  max(skipped_ticks_total_max) as \"skipped_ticks_total_max?\"
from parts
group by 1
order by 1;
"
  |> pog.query
  |> pog.parameter(pog.text(r_vm_id))
  |> pog.parameter(pog.int(arg_2))
  |> pog.parameter(pog.int(arg_3))
  |> pog.parameter(pog.int(arg_4))
  |> pog.parameter(pog.int(arg_5))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `observe_snapshots_after` query
/// defined in `./src/control_plane/persistence/sql/observe_snapshots_after.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type ObserveSnapshotsAfterRow {
  ObserveSnapshotsAfterRow(boot_ms: Int, seq: Int, body: String)
}

/// One VM's snapshots after the cursor `(boot_ms, seq)`, oldest first, at most
/// `$4`. A cursor from an earlier boot sorts before the rest of this boot, so
/// it comes back as "everything after it", as it should.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn observe_snapshots_after(
  db: pog.Connection,
  vm_id: String,
  arg_2: Int,
  arg_3: Int,
  arg_4: Int,
) -> Result(pog.Returned(ObserveSnapshotsAfterRow), pog.QueryError) {
  let decoder = {
    use boot_ms <- decode.field(0, decode.int)
    use seq <- decode.field(1, decode.int)
    use body <- decode.field(2, decode.string)
    decode.success(ObserveSnapshotsAfterRow(boot_ms:, seq:, body:))
  }

  "-- One VM's snapshots after the cursor `(boot_ms, seq)`, oldest first, at most
-- `$4`. A cursor from an earlier boot sorts before the rest of this boot, so
-- it comes back as \"everything after it\", as it should.
select boot_ms, seq, body::text as body
from observe_snapshots
where vm_id = $1
  and (boot_ms, seq) > ($2, $3)
order by boot_ms, seq
limit $4;
"
  |> pog.query
  |> pog.parameter(pog.text(vm_id))
  |> pog.parameter(pog.int(arg_2))
  |> pog.parameter(pog.int(arg_3))
  |> pog.parameter(pog.int(arg_4))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `observe_snapshots_newest` query
/// defined in `./src/control_plane/persistence/sql/observe_snapshots_newest.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type ObserveSnapshotsNewestRow {
  ObserveSnapshotsNewestRow(boot_ms: Int, seq: Int, body: String)
}

/// The newest `$2` snapshots of one VM, newest first, with their bodies as JSON
/// text (passed on to the reader untouched).
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn observe_snapshots_newest(
  db: pog.Connection,
  vm_id: String,
  arg_2: Int,
) -> Result(pog.Returned(ObserveSnapshotsNewestRow), pog.QueryError) {
  let decoder = {
    use boot_ms <- decode.field(0, decode.int)
    use seq <- decode.field(1, decode.int)
    use body <- decode.field(2, decode.string)
    decode.success(ObserveSnapshotsNewestRow(boot_ms:, seq:, body:))
  }

  "-- The newest `$2` snapshots of one VM, newest first, with their bodies as JSON
-- text (passed on to the reader untouched).
select boot_ms, seq, body::text as body
from observe_snapshots
where vm_id = $1
order by boot_ms desc, seq desc
limit $2;
"
  |> pog.query
  |> pog.parameter(pog.text(vm_id))
  |> pog.parameter(pog.int(arg_2))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// Stores what the collector took from the nodes: one JSON array, one element
/// per snapshot, with its scalars and its whole body (see observe/store.gleam
/// for the shape). All three tables in one statement, so a snapshot is either
/// in all of them or in none.
///
/// A snapshot already stored (same vm, boot and seq) is left as it is: after a
/// control-plane restart the collector fetches some of them again, and that
/// must add nothing. The rollups are added to from the samples this statement
/// actually inserted (`returning` leaves out the conflicts), so a snapshot
/// written twice is counted once there too.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn observe_store(
  db: pog.Connection,
  arg_1: Json,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  let decoder = decode.map(decode.dynamic, fn(_) { Nil })

  "-- Stores what the collector took from the nodes: one JSON array, one element
-- per snapshot, with its scalars and its whole body (see observe/store.gleam
-- for the shape). All three tables in one statement, so a snapshot is either
-- in all of them or in none.
--
-- A snapshot already stored (same vm, boot and seq) is left as it is: after a
-- control-plane restart the collector fetches some of them again, and that
-- must add nothing. The rollups are added to from the samples this statement
-- actually inserted (`returning` leaves out the conflicts), so a snapshot
-- written twice is counted once there too.
with input as (
  select *
  from jsonb_to_recordset($1::jsonb) as r(
    vm_id text,
    boot_ms bigint,
    seq bigint,
    taken_at_ms bigint,
    memory_total bigint,
    memory_processes bigint,
    memory_binary bigint,
    memory_ets bigint,
    process_count integer,
    run_queue integer,
    port_count integer,
    reductions_delta bigint,
    max_message_queue_len integer,
    scan_us integer,
    interval_ms_effective integer,
    dropped_total bigint,
    skipped_ticks_total bigint,
    body jsonb
  )
),
samples as (
  insert into observe_samples (
    vm_id, boot_ms, seq, taken_at,
    memory_total, memory_processes, memory_binary, memory_ets,
    process_count, run_queue, port_count, reductions_delta,
    max_message_queue_len, scan_us, interval_ms_effective,
    dropped_total, skipped_ticks_total
  )
  select
    vm_id, boot_ms, seq, timestamp 'epoch' + taken_at_ms * interval '1 millisecond',
    memory_total, memory_processes, memory_binary, memory_ets,
    process_count, run_queue, port_count, reductions_delta,
    max_message_queue_len, scan_us, interval_ms_effective,
    dropped_total, skipped_ticks_total
  from input
  on conflict do nothing
  returning *
),
rollups as (
  insert into observe_rollups (
    vm_id, period_ms, bucket, samples,
    memory_total_sum, memory_total_n, memory_total_max,
    memory_processes_sum, memory_processes_n, memory_processes_max,
    memory_binary_sum, memory_binary_n, memory_binary_max,
    memory_ets_sum, memory_ets_n, memory_ets_max,
    process_count_sum, process_count_n, process_count_max,
    run_queue_sum, run_queue_n, run_queue_max,
    port_count_sum, port_count_n, port_count_max,
    reductions_delta_sum, reductions_delta_n, reductions_delta_max,
    max_message_queue_len_sum, max_message_queue_len_n, max_message_queue_len_max,
    scan_us_sum, scan_us_n, scan_us_max,
    interval_ms_effective_sum, interval_ms_effective_n, interval_ms_effective_max,
    dropped_total_sum, dropped_total_n, dropped_total_max,
    skipped_ticks_total_sum, skipped_ticks_total_n, skipped_ticks_total_max
  )
  select
    s.vm_id,
    p.period_ms,
    date_bin(p.period_ms * interval '1 millisecond', s.taken_at, timestamp 'epoch'),
    count(*),
    coalesce(sum(s.memory_total), 0), count(s.memory_total), max(s.memory_total),
    coalesce(sum(s.memory_processes), 0), count(s.memory_processes), max(s.memory_processes),
    coalesce(sum(s.memory_binary), 0), count(s.memory_binary), max(s.memory_binary),
    coalesce(sum(s.memory_ets), 0), count(s.memory_ets), max(s.memory_ets),
    coalesce(sum(s.process_count), 0), count(s.process_count), max(s.process_count),
    coalesce(sum(s.run_queue), 0), count(s.run_queue), max(s.run_queue),
    coalesce(sum(s.port_count), 0), count(s.port_count), max(s.port_count),
    coalesce(sum(s.reductions_delta), 0), count(s.reductions_delta), max(s.reductions_delta),
    coalesce(sum(s.max_message_queue_len), 0), count(s.max_message_queue_len), max(s.max_message_queue_len),
    coalesce(sum(s.scan_us), 0), count(s.scan_us), max(s.scan_us),
    coalesce(sum(s.interval_ms_effective), 0), count(s.interval_ms_effective), max(s.interval_ms_effective),
    coalesce(sum(s.dropped_total), 0), count(s.dropped_total), max(s.dropped_total),
    coalesce(sum(s.skipped_ticks_total), 0), count(s.skipped_ticks_total), max(s.skipped_ticks_total)
  from samples as s
  cross join (values (60000::bigint), (600000::bigint), (3600000::bigint)) as p(period_ms)
  group by 1, 2, 3
  on conflict (vm_id, period_ms, bucket) do update set
    samples = observe_rollups.samples + excluded.samples,
    memory_total_sum = observe_rollups.memory_total_sum + excluded.memory_total_sum,
    memory_total_n = observe_rollups.memory_total_n + excluded.memory_total_n,
    memory_total_max = greatest(observe_rollups.memory_total_max, excluded.memory_total_max),
    memory_processes_sum = observe_rollups.memory_processes_sum + excluded.memory_processes_sum,
    memory_processes_n = observe_rollups.memory_processes_n + excluded.memory_processes_n,
    memory_processes_max = greatest(observe_rollups.memory_processes_max, excluded.memory_processes_max),
    memory_binary_sum = observe_rollups.memory_binary_sum + excluded.memory_binary_sum,
    memory_binary_n = observe_rollups.memory_binary_n + excluded.memory_binary_n,
    memory_binary_max = greatest(observe_rollups.memory_binary_max, excluded.memory_binary_max),
    memory_ets_sum = observe_rollups.memory_ets_sum + excluded.memory_ets_sum,
    memory_ets_n = observe_rollups.memory_ets_n + excluded.memory_ets_n,
    memory_ets_max = greatest(observe_rollups.memory_ets_max, excluded.memory_ets_max),
    process_count_sum = observe_rollups.process_count_sum + excluded.process_count_sum,
    process_count_n = observe_rollups.process_count_n + excluded.process_count_n,
    process_count_max = greatest(observe_rollups.process_count_max, excluded.process_count_max),
    run_queue_sum = observe_rollups.run_queue_sum + excluded.run_queue_sum,
    run_queue_n = observe_rollups.run_queue_n + excluded.run_queue_n,
    run_queue_max = greatest(observe_rollups.run_queue_max, excluded.run_queue_max),
    port_count_sum = observe_rollups.port_count_sum + excluded.port_count_sum,
    port_count_n = observe_rollups.port_count_n + excluded.port_count_n,
    port_count_max = greatest(observe_rollups.port_count_max, excluded.port_count_max),
    reductions_delta_sum = observe_rollups.reductions_delta_sum + excluded.reductions_delta_sum,
    reductions_delta_n = observe_rollups.reductions_delta_n + excluded.reductions_delta_n,
    reductions_delta_max = greatest(observe_rollups.reductions_delta_max, excluded.reductions_delta_max),
    max_message_queue_len_sum = observe_rollups.max_message_queue_len_sum + excluded.max_message_queue_len_sum,
    max_message_queue_len_n = observe_rollups.max_message_queue_len_n + excluded.max_message_queue_len_n,
    max_message_queue_len_max = greatest(observe_rollups.max_message_queue_len_max, excluded.max_message_queue_len_max),
    scan_us_sum = observe_rollups.scan_us_sum + excluded.scan_us_sum,
    scan_us_n = observe_rollups.scan_us_n + excluded.scan_us_n,
    scan_us_max = greatest(observe_rollups.scan_us_max, excluded.scan_us_max),
    interval_ms_effective_sum = observe_rollups.interval_ms_effective_sum + excluded.interval_ms_effective_sum,
    interval_ms_effective_n = observe_rollups.interval_ms_effective_n + excluded.interval_ms_effective_n,
    interval_ms_effective_max = greatest(observe_rollups.interval_ms_effective_max, excluded.interval_ms_effective_max),
    dropped_total_sum = observe_rollups.dropped_total_sum + excluded.dropped_total_sum,
    dropped_total_n = observe_rollups.dropped_total_n + excluded.dropped_total_n,
    dropped_total_max = greatest(observe_rollups.dropped_total_max, excluded.dropped_total_max),
    skipped_ticks_total_sum = observe_rollups.skipped_ticks_total_sum + excluded.skipped_ticks_total_sum,
    skipped_ticks_total_n = observe_rollups.skipped_ticks_total_n + excluded.skipped_ticks_total_n,
    skipped_ticks_total_max = greatest(observe_rollups.skipped_ticks_total_max, excluded.skipped_ticks_total_max)
)
insert into observe_snapshots (vm_id, boot_ms, seq, taken_at, body)
select vm_id, boot_ms, seq, timestamp 'epoch' + taken_at_ms * interval '1 millisecond', body
from input
on conflict do nothing;
"
  |> pog.query
  |> pog.parameter(pog.text(json.to_string(arg_1)))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `put_acme_challenge` query
/// defined in `./src/control_plane/persistence/sql/put_acme_challenge.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type PutAcmeChallengeRow {
  PutAcmeChallengeRow(token: String)
}

/// Runs the `put_acme_challenge` query
/// defined in `./src/control_plane/persistence/sql/put_acme_challenge.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn put_acme_challenge(
  db: pog.Connection,
  arg_1: String,
  arg_2: String,
  arg_3: String,
  arg_4: Timestamp,
) -> Result(pog.Returned(PutAcmeChallengeRow), pog.QueryError) {
  let decoder = {
    use token <- decode.field(0, decode.string)
    decode.success(PutAcmeChallengeRow(token:))
  }

  "insert into acme_challenges (token, key_authorization, domain, expires_at)
values ($1, $2, $3, $4)
on conflict (token) do update
  set key_authorization = excluded.key_authorization,
      domain = excluded.domain,
      expires_at = excluded.expires_at
returning token;
"
  |> pog.query
  |> pog.parameter(pog.text(arg_1))
  |> pog.parameter(pog.text(arg_2))
  |> pog.parameter(pog.text(arg_3))
  |> pog.parameter(pog.timestamp(arg_4))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `record_release_image` query
/// defined in `./src/control_plane/persistence/sql/record_release_image.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type RecordReleaseImageRow {
  RecordReleaseImageRow(
    release_id: Uuid,
    rootfs_source: String,
    rootfs_sha256: String,
    created_at: Timestamp,
  )
}

/// Records (or replaces) the rootfs image a release boots from.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn record_release_image(
  db: pog.Connection,
  arg_1: Uuid,
  arg_2: String,
  arg_3: String,
) -> Result(pog.Returned(RecordReleaseImageRow), pog.QueryError) {
  let decoder = {
    use release_id <- decode.field(0, uuid_decoder())
    use rootfs_source <- decode.field(1, decode.string)
    use rootfs_sha256 <- decode.field(2, decode.string)
    use created_at <- decode.field(3, pog.timestamp_decoder())
    decode.success(RecordReleaseImageRow(
      release_id:,
      rootfs_source:,
      rootfs_sha256:,
      created_at:,
    ))
  }

  "-- Records (or replaces) the rootfs image a release boots from.
insert into release_images (release_id, rootfs_source, rootfs_sha256)
values ($1, $2, $3)
on conflict (release_id) do update
  set rootfs_source = excluded.rootfs_source,
      rootfs_sha256 = excluded.rootfs_sha256
returning release_id, rootfs_source, rootfs_sha256, created_at;
"
  |> pog.query
  |> pog.parameter(pog.text(uuid.to_string(arg_1)))
  |> pog.parameter(pog.text(arg_2))
  |> pog.parameter(pog.text(arg_3))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `release_domain_lease` query
/// defined in `./src/control_plane/persistence/sql/release_domain_lease.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type ReleaseDomainLeaseRow {
  ReleaseDomainLeaseRow(domain: String)
}

/// Runs the `release_domain_lease` query
/// defined in `./src/control_plane/persistence/sql/release_domain_lease.sql`.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn release_domain_lease(
  db: pog.Connection,
  domain: String,
  lease_owner: String,
) -> Result(pog.Returned(ReleaseDomainLeaseRow), pog.QueryError) {
  let decoder = {
    use domain <- decode.field(0, decode.string)
    decode.success(ReleaseDomainLeaseRow(domain:))
  }

  "update domains
set lease_owner = null, lease_until = null
where domain = $1 and lease_owner = $2
returning domain;
"
  |> pog.query
  |> pog.parameter(pog.text(domain))
  |> pog.parameter(pog.text(lease_owner))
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

/// A row you get from running the `set_domain_status` query
/// defined in `./src/control_plane/persistence/sql/set_domain_status.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type SetDomainStatusRow {
  SetDomainStatusRow(domain: String)
}

/// Records where issuance stands, without touching the certificate itself.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn set_domain_status(
  db: pog.Connection,
  domain: String,
  arg_2: CertStatus,
  arg_3: String,
  arg_4: Int,
  arg_5: Timestamp,
) -> Result(pog.Returned(SetDomainStatusRow), pog.QueryError) {
  let decoder = {
    use domain <- decode.field(0, decode.string)
    decode.success(SetDomainStatusRow(domain:))
  }

  "-- Records where issuance stands, without touching the certificate itself.
update domains
set status = $2,
    last_error = nullif($3, ''),
    failures = $4,
    next_attempt_at = $5,
    updated_at = (now() at time zone 'utc')
where domain = $1
returning domain;
"
  |> pog.query
  |> pog.parameter(pog.text(domain))
  |> pog.parameter(cert_status_encoder(arg_2))
  |> pog.parameter(pog.text(arg_3))
  |> pog.parameter(pog.int(arg_4))
  |> pog.parameter(pog.timestamp(arg_5))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `store_domain_certificate` query
/// defined in `./src/control_plane/persistence/sql/store_domain_certificate.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type StoreDomainCertificateRow {
  StoreDomainCertificateRow(domain: String)
}

/// A new certificate is in force: chain, sealed key, validity and when
/// renewal is due; the failure count and error are cleared.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn store_domain_certificate(
  db: pog.Connection,
  domain: String,
  arg_2: String,
  arg_3: BitArray,
  arg_4: Timestamp,
  arg_5: Timestamp,
  arg_6: Timestamp,
) -> Result(pog.Returned(StoreDomainCertificateRow), pog.QueryError) {
  let decoder = {
    use domain <- decode.field(0, decode.string)
    decode.success(StoreDomainCertificateRow(domain:))
  }

  "-- A new certificate is in force: chain, sealed key, validity and when
-- renewal is due; the failure count and error are cleared.
update domains
set status = 'issued',
    cert_chain_pem = $2,
    cert_key_sealed = $3,
    not_before = $4,
    not_after = $5,
    renew_after = $6,
    last_error = null,
    failures = 0,
    next_attempt_at = $6,
    updated_at = (now() at time zone 'utc')
where domain = $1
returning domain;
"
  |> pog.query
  |> pog.parameter(pog.text(domain))
  |> pog.parameter(pog.text(arg_2))
  |> pog.parameter(pog.bytea(arg_3))
  |> pog.parameter(pog.timestamp(arg_4))
  |> pog.parameter(pog.timestamp(arg_5))
  |> pog.parameter(pog.timestamp(arg_6))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `update_hot_deploy_status` query
/// defined in `./src/control_plane/persistence/sql/update_hot_deploy_status.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type UpdateHotDeployStatusRow {
  UpdateHotDeployStatusRow(
    id: Uuid,
    placement_id: Uuid,
    from_release_id: Uuid,
    to_release_id: Uuid,
    release_app: String,
    from_vsn: String,
    to_vsn: String,
    package_source: String,
    package_sha256: String,
    status: HotUpgradeStatus,
    reason: Option(String),
    created_at: Timestamp,
    updated_at: Timestamp,
  )
}

/// Moves a hot rollout to its next state (see the create_hot_deploys
/// migration), with the reason when it ends anywhere but committed.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn update_hot_deploy_status(
  db: pog.Connection,
  id: Uuid,
  arg_2: HotUpgradeStatus,
  arg_3: String,
) -> Result(pog.Returned(UpdateHotDeployStatusRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, uuid_decoder())
    use placement_id <- decode.field(1, uuid_decoder())
    use from_release_id <- decode.field(2, uuid_decoder())
    use to_release_id <- decode.field(3, uuid_decoder())
    use release_app <- decode.field(4, decode.string)
    use from_vsn <- decode.field(5, decode.string)
    use to_vsn <- decode.field(6, decode.string)
    use package_source <- decode.field(7, decode.string)
    use package_sha256 <- decode.field(8, decode.string)
    use status <- decode.field(9, hot_upgrade_status_decoder())
    use reason <- decode.field(10, decode.optional(decode.string))
    use created_at <- decode.field(11, pog.timestamp_decoder())
    use updated_at <- decode.field(12, pog.timestamp_decoder())
    decode.success(UpdateHotDeployStatusRow(
      id:,
      placement_id:,
      from_release_id:,
      to_release_id:,
      release_app:,
      from_vsn:,
      to_vsn:,
      package_source:,
      package_sha256:,
      status:,
      reason:,
      created_at:,
      updated_at:,
    ))
  }

  "-- Moves a hot rollout to its next state (see the create_hot_deploys
-- migration), with the reason when it ends anywhere but committed.
update hot_deploys
set status = $2, reason = $3, updated_at = (now() at time zone 'utc')
where id = $1
returning id, placement_id, from_release_id, to_release_id, release_app, from_vsn, to_vsn, package_source, package_sha256, status, reason, created_at, updated_at;
"
  |> pog.query
  |> pog.parameter(pog.text(uuid.to_string(id)))
  |> pog.parameter(hot_upgrade_status_encoder(arg_2))
  |> pog.parameter(pog.text(arg_3))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `update_hot_upgrade_attempt_status` query
/// defined in `./src/control_plane/persistence/sql/update_hot_upgrade_attempt_status.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type UpdateHotUpgradeAttemptStatusRow {
  UpdateHotUpgradeAttemptStatusRow(
    id: Uuid,
    instance_id: Uuid,
    from_release_id: Uuid,
    to_release_id: Uuid,
    status: HotUpgradeStatus,
    detail: Option(String),
    created_at: Timestamp,
    updated_at: Timestamp,
  )
}

/// Transitions one attempt's status - pending -> installed on a
/// successful `install_release`, installed -> permanent on a successful
/// `make_permanent`, pending/installed -> failed on any error along the
/// way (`detail` carries node-agent's/the guest agent's own reason
/// text, `None` when there's nothing more specific than the status
/// itself to say).
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn update_hot_upgrade_attempt_status(
  db: pog.Connection,
  id: Uuid,
  arg_2: HotUpgradeStatus,
  arg_3: String,
) -> Result(pog.Returned(UpdateHotUpgradeAttemptStatusRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, uuid_decoder())
    use instance_id <- decode.field(1, uuid_decoder())
    use from_release_id <- decode.field(2, uuid_decoder())
    use to_release_id <- decode.field(3, uuid_decoder())
    use status <- decode.field(4, hot_upgrade_status_decoder())
    use detail <- decode.field(5, decode.optional(decode.string))
    use created_at <- decode.field(6, pog.timestamp_decoder())
    use updated_at <- decode.field(7, pog.timestamp_decoder())
    decode.success(UpdateHotUpgradeAttemptStatusRow(
      id:,
      instance_id:,
      from_release_id:,
      to_release_id:,
      status:,
      detail:,
      created_at:,
      updated_at:,
    ))
  }

  "-- Transitions one attempt's status - pending -> installed on a
-- successful `install_release`, installed -> permanent on a successful
-- `make_permanent`, pending/installed -> failed on any error along the
-- way (`detail` carries node-agent's/the guest agent's own reason
-- text, `None` when there's nothing more specific than the status
-- itself to say).
update hot_upgrade_attempts
set status = $2, detail = $3, updated_at = (now() at time zone 'utc')
where id = $1
returning id, instance_id, from_release_id, to_release_id, status, detail, created_at, updated_at;
"
  |> pog.query
  |> pog.parameter(pog.text(uuid.to_string(id)))
  |> pog.parameter(hot_upgrade_status_encoder(arg_2))
  |> pog.parameter(pog.text(arg_3))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `update_instance_release` query
/// defined in `./src/control_plane/persistence/sql/update_instance_release.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type UpdateInstanceReleaseRow {
  UpdateInstanceReleaseRow(
    id: Uuid,
    placement_id: Uuid,
    node_id: Uuid,
    release_id: Uuid,
    status: InstanceStatus,
    started_at: Timestamp,
  )
}

/// Repoints a running instance at the release it's actually running -
/// called once a hot upgrade reaches 'permanent': unlike a cold deploy
/// (a brand-new `Instance` row per release), a hot upgrade keeps the
/// same instance/pid/process alive and just changes what code it's
/// running, so this is the only place `instances.release_id` is ever
/// updated in place rather than being fixed at `create_instance` time.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn update_instance_release(
  db: pog.Connection,
  id: Uuid,
  release_id: Uuid,
) -> Result(pog.Returned(UpdateInstanceReleaseRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, uuid_decoder())
    use placement_id <- decode.field(1, uuid_decoder())
    use node_id <- decode.field(2, uuid_decoder())
    use release_id <- decode.field(3, uuid_decoder())
    use status <- decode.field(4, instance_status_decoder())
    use started_at <- decode.field(5, pog.timestamp_decoder())
    decode.success(UpdateInstanceReleaseRow(
      id:,
      placement_id:,
      node_id:,
      release_id:,
      status:,
      started_at:,
    ))
  }

  "-- Repoints a running instance at the release it's actually running -
-- called once a hot upgrade reaches 'permanent': unlike a cold deploy
-- (a brand-new `Instance` row per release), a hot upgrade keeps the
-- same instance/pid/process alive and just changes what code it's
-- running, so this is the only place `instances.release_id` is ever
-- updated in place rather than being fixed at `create_instance` time.
update instances
set release_id = $2
where id = $1
returning id, placement_id, node_id, release_id, status, started_at;
"
  |> pog.query
  |> pog.parameter(pog.text(uuid.to_string(id)))
  |> pog.parameter(pog.text(uuid.to_string(release_id)))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

/// A row you get from running the `update_instance_status` query
/// defined in `./src/control_plane/persistence/sql/update_instance_status.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type UpdateInstanceStatusRow {
  UpdateInstanceStatusRow(
    id: Uuid,
    placement_id: Uuid,
    node_id: Uuid,
    release_id: Uuid,
    status: InstanceStatus,
    started_at: Timestamp,
  )
}

/// Transitions one instance's lifecycle status - starting -> running on
/// a successful health check, starting -> failed on a failed one,
/// running -> draining on cutover to a newer instance, draining/failed
/// -> stopped once actually deprovisioned.
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn update_instance_status(
  db: pog.Connection,
  id: Uuid,
  status: InstanceStatus,
) -> Result(pog.Returned(UpdateInstanceStatusRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, uuid_decoder())
    use placement_id <- decode.field(1, uuid_decoder())
    use node_id <- decode.field(2, uuid_decoder())
    use release_id <- decode.field(3, uuid_decoder())
    use status <- decode.field(4, instance_status_decoder())
    use started_at <- decode.field(5, pog.timestamp_decoder())
    decode.success(UpdateInstanceStatusRow(
      id:,
      placement_id:,
      node_id:,
      release_id:,
      status:,
      started_at:,
    ))
  }

  "-- Transitions one instance's lifecycle status - starting -> running on
-- a successful health check, starting -> failed on a failed one,
-- running -> draining on cutover to a newer instance, draining/failed
-- -> stopped once actually deprovisioned.
update instances
set status = $2
where id = $1
returning id, placement_id, node_id, release_id, status, started_at;
"
  |> pog.query
  |> pog.parameter(pog.text(uuid.to_string(id)))
  |> pog.parameter(instance_status_encoder(status))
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

/// A row you get from running the `upsert_placement` query
/// defined in `./src/control_plane/persistence/sql/upsert_placement.sql`.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type UpsertPlacementRow {
  UpsertPlacementRow(
    id: Uuid,
    app_id: Uuid,
    region_id: Uuid,
    desired_release_id: Uuid,
    desired_replica_count: Int,
    created_at: Timestamp,
    updated_at: Timestamp,
  )
}

/// Creates an app's placement for a region, or updates its desired
/// state if one already exists (the `placements_app_id_region_id_key`
/// unique constraint - see docs/data-model.md §2.7: "an app can have
/// many Placements, one per region it runs in"). A cold deploy of a
/// brand-new app creates the row; a cold deploy of a new release for an
/// app already running in this region just updates desired_release_id/
/// desired_replica_count in place, matching §1a's own workflow ("set
/// Placement.desired_release_id" - not create a second Placement row).
///
/// > 🐿️ This function was generated automatically using v4.7.0 of
/// > the [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub fn upsert_placement(
  db: pog.Connection,
  arg_1: Uuid,
  arg_2: Uuid,
  arg_3: Uuid,
  arg_4: Int,
) -> Result(pog.Returned(UpsertPlacementRow), pog.QueryError) {
  let decoder = {
    use id <- decode.field(0, uuid_decoder())
    use app_id <- decode.field(1, uuid_decoder())
    use region_id <- decode.field(2, uuid_decoder())
    use desired_release_id <- decode.field(3, uuid_decoder())
    use desired_replica_count <- decode.field(4, decode.int)
    use created_at <- decode.field(5, pog.timestamp_decoder())
    use updated_at <- decode.field(6, pog.timestamp_decoder())
    decode.success(UpsertPlacementRow(
      id:,
      app_id:,
      region_id:,
      desired_release_id:,
      desired_replica_count:,
      created_at:,
      updated_at:,
    ))
  }

  "-- Creates an app's placement for a region, or updates its desired
-- state if one already exists (the `placements_app_id_region_id_key`
-- unique constraint - see docs/data-model.md §2.7: \"an app can have
-- many Placements, one per region it runs in\"). A cold deploy of a
-- brand-new app creates the row; a cold deploy of a new release for an
-- app already running in this region just updates desired_release_id/
-- desired_replica_count in place, matching §1a's own workflow (\"set
-- Placement.desired_release_id\" - not create a second Placement row).
insert into placements (app_id, region_id, desired_release_id, desired_replica_count)
values ($1, $2, $3, $4)
on conflict (app_id, region_id) do update
  set desired_release_id = excluded.desired_release_id,
      desired_replica_count = excluded.desired_replica_count,
      updated_at = (now() at time zone 'utc')
returning id, app_id, region_id, desired_release_id, desired_replica_count, created_at, updated_at;
"
  |> pog.query
  |> pog.parameter(pog.text(uuid.to_string(arg_1)))
  |> pog.parameter(pog.text(uuid.to_string(arg_2)))
  |> pog.parameter(pog.text(uuid.to_string(arg_3)))
  |> pog.parameter(pog.int(arg_4))
  |> pog.returning(decoder)
  |> pog.execute(db)
}

// --- Enums -------------------------------------------------------------------

/// Corresponds to the Postgres `cert_status` enum.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type CertStatus {
  CaaBlocked
  IssueFailed
  Renewing
  Issued
  Issuing
  AwaitingDns
}

fn cert_status_decoder() -> decode.Decoder(CertStatus) {
  use cert_status <- decode.then(decode.string)
  case cert_status {
    "caa_blocked" -> decode.success(CaaBlocked)
    "issue_failed" -> decode.success(IssueFailed)
    "renewing" -> decode.success(Renewing)
    "issued" -> decode.success(Issued)
    "issuing" -> decode.success(Issuing)
    "awaiting_dns" -> decode.success(AwaitingDns)
    _ -> decode.failure(CaaBlocked, "CertStatus")
  }
}

fn cert_status_encoder(cert_status) -> pog.Value {
  case cert_status {
    CaaBlocked -> "caa_blocked"
    IssueFailed -> "issue_failed"
    Renewing -> "renewing"
    Issued -> "issued"
    Issuing -> "issuing"
    AwaitingDns -> "awaiting_dns"
  }
  |> pog.text
}

/// Corresponds to the Postgres `domain_kind` enum.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type DomainKind {
  PlatformWildcard
  Custom
}

fn domain_kind_decoder() -> decode.Decoder(DomainKind) {
  use domain_kind <- decode.then(decode.string)
  case domain_kind {
    "platform_wildcard" -> decode.success(PlatformWildcard)
    "custom" -> decode.success(Custom)
    _ -> decode.failure(PlatformWildcard, "DomainKind")
  }
}

fn domain_kind_encoder(domain_kind) -> pog.Value {
  case domain_kind {
    PlatformWildcard -> "platform_wildcard"
    Custom -> "custom"
  }
  |> pog.text
}

/// Corresponds to the Postgres `hot_upgrade_status` enum.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type HotUpgradeStatus {
  RollbackFailed
  RollingBack
  Soaking
  Upgrading
  RolledBack
  Errored
  Permanent
  Installed
  Queued
}

fn hot_upgrade_status_decoder() -> decode.Decoder(HotUpgradeStatus) {
  use hot_upgrade_status <- decode.then(decode.string)
  case hot_upgrade_status {
    "rollback_failed" -> decode.success(RollbackFailed)
    "rolling_back" -> decode.success(RollingBack)
    "soaking" -> decode.success(Soaking)
    "upgrading" -> decode.success(Upgrading)
    "rolled_back" -> decode.success(RolledBack)
    "errored" -> decode.success(Errored)
    "permanent" -> decode.success(Permanent)
    "installed" -> decode.success(Installed)
    "queued" -> decode.success(Queued)
    _ -> decode.failure(RollbackFailed, "HotUpgradeStatus")
  }
}

fn hot_upgrade_status_encoder(hot_upgrade_status) -> pog.Value {
  case hot_upgrade_status {
    RollbackFailed -> "rollback_failed"
    RollingBack -> "rolling_back"
    Soaking -> "soaking"
    Upgrading -> "upgrading"
    RolledBack -> "rolled_back"
    Errored -> "errored"
    Permanent -> "permanent"
    Installed -> "installed"
    Queued -> "queued"
  }
  |> pog.text
}

/// Corresponds to the Postgres `instance_status` enum.
///
/// > 🐿️ This type definition was generated automatically using v4.7.0 of the
/// > [squirrel package](https://github.com/giacomocavalieri/squirrel).
///
pub type InstanceStatus {
  Crashed
  Stopped
  Draining
  Running
  Starting
}

fn instance_status_decoder() -> decode.Decoder(InstanceStatus) {
  use instance_status <- decode.then(decode.string)
  case instance_status {
    "crashed" -> decode.success(Crashed)
    "stopped" -> decode.success(Stopped)
    "draining" -> decode.success(Draining)
    "running" -> decode.success(Running)
    "starting" -> decode.success(Starting)
    _ -> decode.failure(Crashed, "InstanceStatus")
  }
}

fn instance_status_encoder(instance_status) -> pog.Value {
  case instance_status {
    Crashed -> "crashed"
    Stopped -> "stopped"
    Draining -> "draining"
    Running -> "running"
    Starting -> "starting"
  }
  |> pog.text
}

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
