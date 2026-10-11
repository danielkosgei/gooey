//// Domains attached to apps (and the platform wildcard), with their
//// certificate and where issuance stands - see the
//// `create_domains_and_certificates` migration. `control_plane/certs/*`
//// is this module's only caller; domain names are normalised there
//// (`certs/names.gleam`) before they get here.

import control_plane/persistence/error.{type PersistenceError}
import control_plane/persistence/ids.{type ApplicationId}
import control_plane/persistence/sql
import gleam/list
import gleam/option.{type Option}
import gleam/time/timestamp.{type Timestamp}
import pog
import youid/uuid.{type Uuid}

pub type CertStatus {
  /// Attached, but the name doesn't resolve to the edge yet.
  AwaitingDns
  /// The first certificate is being obtained.
  Issuing
  /// Serving a valid certificate.
  Issued
  /// Serving a valid certificate while a new one is obtained.
  Renewing
  /// The last attempt failed (`last_error`); retried with backoff.
  IssueFailed
  /// A CAA record forbids our CA - only the domain's owner can fix it.
  CaaBlocked
}

pub type DomainKind {
  Custom
  PlatformWildcard
}

pub type Domain {
  Domain(
    domain: String,
    app_id: Option(ApplicationId),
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

pub fn attach(
  db: pog.Connection,
  domain: String,
  app_id: ApplicationId,
  target_port: Int,
) -> Result(Domain, PersistenceError) {
  case sql.attach_domain(db, domain, app_id.uuid, sql.Custom, target_port) {
    Ok(pog.Returned(_, [r])) ->
      Ok(from_columns(
        r.domain,
        r.app_id,
        r.kind,
        r.target_port,
        r.status,
        r.cert_chain_pem,
        r.cert_key_sealed,
        r.not_before,
        r.not_after,
        r.renew_after,
        r.last_error,
        r.failures,
        r.next_attempt_at,
        r.lease_owner,
        r.lease_until,
      ))
    Ok(_) -> Error(error.Other("expected exactly one row back from insert"))
    Error(err) -> Error(error.from_query_error(err))
  }
}

/// Records the platform wildcard; a no-op if it's already there.
pub fn attach_platform_wildcard(
  db: pog.Connection,
  domain: String,
) -> Result(Nil, PersistenceError) {
  case sql.attach_platform_wildcard(db, domain) {
    Ok(_) -> Ok(Nil)
    Error(err) -> Error(error.from_query_error(err))
  }
}

pub fn get(
  db: pog.Connection,
  domain: String,
) -> Result(Domain, PersistenceError) {
  case sql.get_domain(db, domain) {
    Ok(pog.Returned(_, [r])) ->
      Ok(from_columns(
        r.domain,
        r.app_id,
        r.kind,
        r.target_port,
        r.status,
        r.cert_chain_pem,
        r.cert_key_sealed,
        r.not_before,
        r.not_after,
        r.renew_after,
        r.last_error,
        r.failures,
        r.next_attempt_at,
        r.lease_owner,
        r.lease_until,
      ))
    Ok(pog.Returned(_, [])) -> Error(error.NotFound)
    Ok(_) -> Error(error.Other("expected at most one row"))
    Error(err) -> Error(error.from_query_error(err))
  }
}

pub fn list_all(db: pog.Connection) -> Result(List(Domain), PersistenceError) {
  case sql.list_domains(db) {
    Ok(pog.Returned(_, rows)) ->
      Ok(
        list.map(rows, fn(r) {
          from_columns(
            r.domain,
            r.app_id,
            r.kind,
            r.target_port,
            r.status,
            r.cert_chain_pem,
            r.cert_key_sealed,
            r.not_before,
            r.not_after,
            r.renew_after,
            r.last_error,
            r.failures,
            r.next_attempt_at,
            r.lease_owner,
            r.lease_until,
          )
        }),
      )
    Error(err) -> Error(error.from_query_error(err))
  }
}

pub fn detach(
  db: pog.Connection,
  domain: String,
) -> Result(Nil, PersistenceError) {
  case sql.detach_domain(db, domain) {
    Ok(pog.Returned(_, [_])) -> Ok(Nil)
    Ok(_) -> Error(error.NotFound)
    Error(err) -> Error(error.from_query_error(err))
  }
}

/// Takes the issuance lease for `seconds` if no one else holds a live one.
/// `False`: another issuer has it.
pub fn acquire_lease(
  db: pog.Connection,
  domain: String,
  owner: String,
  seconds: Float,
) -> Result(Bool, PersistenceError) {
  case sql.acquire_domain_lease(db, domain, owner, seconds) {
    Ok(pog.Returned(_, [_])) -> Ok(True)
    Ok(_) -> Ok(False)
    Error(err) -> Error(error.from_query_error(err))
  }
}

pub fn release_lease(
  db: pog.Connection,
  domain: String,
  owner: String,
) -> Result(Nil, PersistenceError) {
  case sql.release_domain_lease(db, domain, owner) {
    Ok(_) -> Ok(Nil)
    Error(err) -> Error(error.from_query_error(err))
  }
}

/// Where issuance stands; `last_error` is `""` when there's none.
pub fn set_status(
  db: pog.Connection,
  domain: String,
  status: CertStatus,
  last_error: String,
  failures: Int,
  next_attempt_at: Timestamp,
) -> Result(Nil, PersistenceError) {
  case
    sql.set_domain_status(
      db,
      domain,
      to_sql_status(status),
      last_error,
      failures,
      next_attempt_at,
    )
  {
    Ok(pog.Returned(_, [_])) -> Ok(Nil)
    Ok(_) -> Error(error.NotFound)
    Error(err) -> Error(error.from_query_error(err))
  }
}

/// A new certificate is in force (status `Issued`, errors cleared).
pub fn store_certificate(
  db: pog.Connection,
  domain: String,
  chain_pem: String,
  key_sealed: BitArray,
  not_before: Timestamp,
  not_after: Timestamp,
  renew_after: Timestamp,
) -> Result(Nil, PersistenceError) {
  case
    sql.store_domain_certificate(
      db,
      domain,
      chain_pem,
      key_sealed,
      not_before,
      not_after,
      renew_after,
    )
  {
    Ok(pog.Returned(_, [_])) -> Ok(Nil)
    Ok(_) -> Error(error.NotFound)
    Error(err) -> Error(error.from_query_error(err))
  }
}

/// Where to forward a domain's requests until edge routing exists: one
/// running instance of its app.
pub type Route {
  Route(target_port: Int, instance_id: Uuid, node_id: Uuid, mesh_ip: String)
}

pub fn find_route(
  db: pog.Connection,
  domain: String,
) -> Result(Route, PersistenceError) {
  case sql.find_route_for_domain(db, domain) {
    Ok(pog.Returned(_, [r])) ->
      Ok(Route(r.target_port, r.instance_id, r.node_id, r.mesh_ip))
    Ok(_) -> Error(error.NotFound)
    Error(err) -> Error(error.from_query_error(err))
  }
}

fn to_sql_status(status: CertStatus) -> sql.CertStatus {
  case status {
    AwaitingDns -> sql.AwaitingDns
    Issuing -> sql.Issuing
    Issued -> sql.Issued
    Renewing -> sql.Renewing
    IssueFailed -> sql.IssueFailed
    CaaBlocked -> sql.CaaBlocked
  }
}

fn from_sql_status(status: sql.CertStatus) -> CertStatus {
  case status {
    sql.AwaitingDns -> AwaitingDns
    sql.Issuing -> Issuing
    sql.Issued -> Issued
    sql.Renewing -> Renewing
    sql.IssueFailed -> IssueFailed
    sql.CaaBlocked -> CaaBlocked
  }
}

/// The status name as stored and shown (CLI, dashboard).
pub fn status_name(status: CertStatus) -> String {
  case status {
    AwaitingDns -> "awaiting_dns"
    Issuing -> "issuing"
    Issued -> "issued"
    Renewing -> "renewing"
    IssueFailed -> "issue_failed"
    CaaBlocked -> "caa_blocked"
  }
}

fn from_columns(
  domain: String,
  app_id: Option(Uuid),
  kind: sql.DomainKind,
  target_port: Int,
  status: sql.CertStatus,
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
) -> Domain {
  Domain(
    domain:,
    app_id: option.map(app_id, ids.ApplicationId),
    kind: case kind {
      sql.Custom -> Custom
      sql.PlatformWildcard -> PlatformWildcard
    },
    target_port:,
    status: from_sql_status(status),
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
  )
}
