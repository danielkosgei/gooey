//// One certificate order for one domain, start to finish (docs/edge-tls.md
//// §Issuance): take the domain's lease - one issuer per domain across all
//// control-plane nodes - check DNS and CAA, order with the stored ACME
//// account, answer the challenges, store the sealed result and tell the
//// edges. A failure is written down (`status`, `last_error`) with a
//// backoff before the next attempt.

import control_plane/certs/acme.{Challenger, Dns01, Http01}
import control_plane/certs/config.{type Config}
import control_plane/certs/dns01
import control_plane/certs/edge_event.{
  type EdgeEvent, CertIssued, ChallengeAdded, ChallengeRemoved,
}
import control_plane/certs/names
import control_plane/certs/preflight
import control_plane/certs/renewal
import control_plane/certs/sealed
import control_plane/persistence/acme as acme_store
import control_plane/persistence/domains.{type CertStatus, type Domain}
import control_plane/persistence/error
import gleam/bit_array
import gleam/erlang/process
import gleam/float
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}
import pog

pub type Mode {
  /// From the scheduler: only if still due once the lease is held.
  Scheduled
  /// Now, whatever the renewal time says (`renew <domain>`).
  Forced
  /// A real order against `dry_run_directory`, validated end to end, but
  /// the certificate is thrown away: nothing stored, nothing served,
  /// nothing about the domain changed.
  DryRun
}

pub type Outcome {
  Issued(domain: String, not_after: Timestamp)
  DryRunPassed(domain: String, not_after: Timestamp, names: List(String))
  Skipped(reason: String)
}

pub type Deps {
  Deps(
    db: pog.Connection,
    config: Config,
    /// This issuer's name in the lease (node and process).
    owner: String,
    notify: fn(EdgeEvent) -> Nil,
  )
}

/// How long an HTTP-01 answer stays servable - well past any order's
/// timeout; `cleanup` deletes it sooner.
const challenge_ttl_seconds = 3600

pub fn run(deps: Deps, domain: String, mode: Mode) -> Result(Outcome, String) {
  use _ <- result.try(
    domains.get(deps.db, domain) |> result.map_error(db_error(domain, _)),
  )
  let seconds = int.to_float(deps.config.lease_seconds)
  case domains.acquire_lease(deps.db, domain, deps.owner, seconds) {
    Error(err) -> Error(db_error(domain, err))
    Ok(False) -> Ok(Skipped("another issuer holds the lease on " <> domain))
    Ok(True) -> {
      let outcome = leased(deps, domain, mode)
      let _ = domains.release_lease(deps.db, domain, deps.owner)
      outcome
    }
  }
}

fn leased(deps: Deps, domain: String, mode: Mode) -> Result(Outcome, String) {
  // Read again under the lease: the scan's copy may be stale.
  use row <- result.try(
    domains.get(deps.db, domain) |> result.map_error(db_error(domain, _)),
  )
  let now = timestamp.system_time()
  case covering_wildcard(deps.config, row), mode {
    Some(wildcard), _ ->
      Ok(Skipped(domain <> " is served by the " <> wildcard <> " certificate"))
    None, Scheduled ->
      case renewal.still_due(now, row) {
        True -> attempt(deps, row, mode)
        False -> Ok(Skipped(domain <> " is not due"))
      }
    None, _ -> attempt(deps, row, mode)
  }
}

fn attempt(deps: Deps, row: Domain, mode: Mode) -> Result(Outcome, String) {
  let http01 = row.kind == domains.Custom
  case preflight.check(deps.config, row.domain, http01) {
    Error(preflight.NotPointed(reason)) ->
      failed(deps, row, mode, domains.AwaitingDns, reason)
    Error(preflight.CaaForbids(reason)) ->
      failed(deps, row, mode, domains.CaaBlocked, reason)
    Ok(Nil) -> {
      mark_in_progress(deps, row, mode)
      case order(deps, row, mode) {
        Ok(#(session, chain, key)) ->
          issued(deps, row, mode, session, chain, key)
        Error(reason) -> {
          // The CA's own CAA check (`urn:ietf:params:acme:error:caa`)
          // can disagree with ours - its view of DNS is the one that
          // counts.
          let status = case string.contains(reason, "error:caa") {
            True -> domains.CaaBlocked
            False -> domains.IssueFailed
          }
          failed(deps, row, mode, status, reason)
        }
      }
    }
  }
}

fn mark_in_progress(deps: Deps, row: Domain, mode: Mode) -> Nil {
  case mode {
    DryRun -> Nil
    _ -> {
      let status = case row.cert_chain_pem {
        Some(_) -> domains.Renewing
        None -> domains.Issuing
      }
      let _ =
        domains.set_status(
          deps.db,
          row.domain,
          status,
          option.unwrap(row.last_error, ""),
          row.failures,
          row.next_attempt_at,
        )
      Nil
    }
  }
}

fn order(
  deps: Deps,
  row: Domain,
  mode: Mode,
) -> Result(#(acme.Session, String, BitArray), String) {
  let config = deps.config
  let directory = case mode {
    DryRun -> config.dry_run_directory
    _ -> config.directory_url
  }
  use session <- result.try(account(deps, directory))
  let challenger =
    Challenger(
      present: fn(kind, name, token, value) {
        case kind, config.dns01 {
          Http01, _ -> present_http01(deps, name, token, value)
          Dns01, Some(provider) -> {
            use Nil <- result.map(dns01.present(provider, name, value))
            process.sleep(config.dns01_propagation_ms)
          }
          Dns01, None ->
            Error(
              "no DNS-01 provider configured for "
              <> name
              <> " (GOOEY_CLOUDFLARE_API_TOKEN, GOOEY_CLOUDFLARE_ZONE_ID)",
            )
        }
      },
      cleanup: fn(kind, name, token, value) {
        case kind, config.dns01 {
          Http01, _ -> {
            let _ = acme_store.delete_challenge(deps.db, token)
            deps.notify(ChallengeRemoved(token))
          }
          Dns01, Some(provider) -> dns01.cleanup(provider, name, value)
          Dns01, None -> Nil
        }
      },
    )
  use #(chain, key) <- result.map(acme.obtain(
    session,
    [row.domain],
    challenger,
    config.poll_ms,
    config.order_timeout_ms,
  ))
  #(session, chain, key)
}

/// Stored first, then pushed: an edge that misses the push (or is asked
/// before it arrives) finds the answer through the gateway's lookup.
fn present_http01(
  deps: Deps,
  domain: String,
  token: String,
  key_authorization: String,
) -> Result(Nil, String) {
  let expires_at =
    timestamp.add(
      timestamp.system_time(),
      duration.seconds(challenge_ttl_seconds),
    )
  let challenge =
    acme_store.Challenge(token, key_authorization, domain, expires_at)
  case acme_store.put_challenge(deps.db, challenge) {
    Ok(Nil) -> {
      deps.notify(ChallengeAdded(token, key_authorization))
      Ok(Nil)
    }
    Error(err) -> Error(db_error(domain, err))
  }
}

fn issued(
  deps: Deps,
  row: Domain,
  mode: Mode,
  session: acme.Session,
  chain: String,
  key: BitArray,
) -> Result(Outcome, String) {
  use #(not_before, not_after, names) <- result.try(acme.certificate_info(chain))
  let not_before = timestamp.from_unix_seconds(not_before)
  let not_after = timestamp.from_unix_seconds(not_after)
  case mode {
    DryRun -> Ok(DryRunPassed(row.domain, not_after, names))
    _ -> {
      let ari = acme.renewal_window(session, chain) |> option.from_result
      let renew_after =
        renewal.renew_after(
          timestamp.system_time(),
          not_before,
          not_after,
          ari,
          float.random(),
        )
      let aad = bit_array.from_string(row.domain)
      let key_sealed = sealed.seal(deps.config.seal_key, key, aad)
      case
        domains.store_certificate(
          deps.db,
          row.domain,
          chain,
          key_sealed,
          not_before,
          not_after,
          renew_after,
        )
      {
        Error(err) -> Error(db_error(row.domain, err))
        Ok(Nil) -> {
          deps.notify(CertIssued(row.domain, chain, key))
          Ok(Issued(row.domain, not_after))
        }
      }
    }
  }
}

/// Records the failure and when to try again; a dry run leaves the
/// domain as it was.
fn failed(
  deps: Deps,
  row: Domain,
  mode: Mode,
  status: CertStatus,
  reason: String,
) -> Result(Outcome, String) {
  case mode {
    DryRun -> Nil
    _ -> {
      let failures = row.failures + 1
      let wait = renewal.backoff_seconds(failures, float.random())
      let next = timestamp.add(timestamp.system_time(), duration.seconds(wait))
      let _ =
        domains.set_status(deps.db, row.domain, status, reason, failures, next)
      Nil
    }
  }
  Error(row.domain <> ": " <> reason)
}

/// The account for `directory`: the stored one, or a new one registered
/// and stored - once. If another issuer registered concurrently, the
/// stored one wins and is used from then on.
fn account(deps: Deps, directory: String) -> Result(acme.Session, String) {
  let config = deps.config
  let aad = bit_array.from_string(directory)
  case acme_store.get_account(deps.db, directory) {
    Ok(stored) -> open_stored(config, stored, aad)
    Error(error.NotFound) -> {
      let key = acme.generate_key()
      use #(_, account_url) <- result.try(acme.open(
        directory,
        config.trust,
        key,
        contact_uris(config.contact),
      ))
      let new =
        acme_store.Account(
          directory,
          account_url,
          sealed.seal(config.seal_key, key, aad),
        )
      use Nil <- result.try(
        acme_store.create_account(deps.db, new)
        |> result.map_error(db_error(directory, _)),
      )
      use stored <- result.try(
        acme_store.get_account(deps.db, directory)
        |> result.map_error(db_error(directory, _)),
      )
      open_stored(config, stored, aad)
    }
    Error(err) -> Error(db_error(directory, err))
  }
}

fn open_stored(
  config: Config,
  stored: acme_store.Account,
  aad: BitArray,
) -> Result(acme.Session, String) {
  use key <- result.try(sealed.unseal(config.seal_key, stored.key_sealed, aad))
  acme.open(
    stored.directory_url,
    config.trust,
    key,
    contact_uris(config.contact),
  )
  |> result.map(fn(opened) { opened.0 })
}

fn contact_uris(contact: List(String)) -> List(String) {
  list.map(contact, fn(c) {
    case c {
      "mailto:" <> _ -> c
      _ -> "mailto:" <> c
    }
  })
}

/// The platform wildcard certificate that serves `row`, if any - its own
/// order would only spend the CA's rate limits.
fn covering_wildcard(config: Config, row: Domain) -> Option(String) {
  case row.kind, config.platform_domain {
    domains.Custom, Some(platform) ->
      case names.covered_by_wildcard(row.domain, platform) {
        True -> Some("*." <> platform)
        False -> None
      }
    _, _ -> None
  }
}

fn db_error(subject: String, err: error.PersistenceError) -> String {
  case err {
    error.NotFound -> subject <> " is not attached"
    _ -> "database error for " <> subject <> ": " <> string.inspect(err)
  }
}
