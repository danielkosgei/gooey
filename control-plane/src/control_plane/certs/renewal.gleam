//// When certificates are due - pure, so it can be tested against a fake
//// clock. The scheduler (`certs/scheduler.gleam`) asks `due` every scan
//// and hands each domain it returns to an issuer; the issuer uses
//// `renew_after` and `backoff_seconds` to write down when to look again.

import control_plane/certs/names
import control_plane/persistence/domains.{type Domain, Custom}
import gleam/float
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}

/// The domains an issuer should work on now: no certificate yet, or one
/// past its renewal time - in both cases only once any backoff
/// (`next_attempt_at`) has passed and nobody holds the lease. A name
/// under the platform domain is skipped: the platform wildcard serves it.
pub fn due(
  now: Timestamp,
  rows: List(Domain),
  platform_domain: Option(String),
) -> List(Domain) {
  list.filter(rows, fn(row) {
    !leased(now, row)
    && !in_future(now, row.next_attempt_at)
    && !covered_by_platform(row, platform_domain)
    && case row.cert_chain_pem, row.renew_after {
      Some(_), Some(renew_after) -> !in_future(now, renew_after)
      _, _ -> True
    }
  })
}

/// Whether `row` needs work now, for a scheduled run that already holds
/// the lease (so the lease itself doesn't count against it): another
/// issuer may have renewed it between the scan and the lease.
pub fn still_due(now: Timestamp, row: Domain) -> Bool {
  !in_future(now, row.next_attempt_at)
  && case row.cert_chain_pem, row.renew_after {
    Some(_), Some(renew_after) -> !in_future(now, renew_after)
    _, _ -> True
  }
}

/// When a new certificate should be renewed. The CA's ACME Renewal Info
/// window wins when there is one (`ari`, Unix seconds): a point in it
/// chosen by `jitter` (0.0-1.0), so a fleet of certificates issued
/// together doesn't renew in one burst - or right away, if the window has
/// already started closing. Otherwise 2/3 of the way through the
/// certificate's lifetime (30 days before the end of a 90-day one).
pub fn renew_after(
  now: Timestamp,
  not_before: Timestamp,
  not_after: Timestamp,
  ari: Option(#(Int, Int)),
  jitter: Float,
) -> Timestamp {
  case ari {
    Some(#(start, end)) if end > start -> {
      let span = int.to_float(end - start)
      let at = start + float.round(span *. clamp(jitter))
      let at = timestamp.from_unix_seconds(at)
      case timestamp.compare(at, now) {
        order.Lt -> now
        _ -> at
      }
    }
    _ -> {
      let lifetime = timestamp.difference(not_before, not_after)
      let seconds = duration.to_seconds(lifetime) *. 2.0 /. 3.0
      timestamp.add(not_before, duration.seconds(float.round(seconds)))
    }
  }
}

/// Seconds to wait after `failures` consecutive failures (1, 2, ...):
/// doubling from a minute, capped at six hours - Let's Encrypt allows
/// only 5 failed validations per name per hour, so a domain that keeps
/// failing must not keep trying. `jitter` (0.0-1.0) spreads the wait
/// over its upper half, so domains failing together (a CA outage) don't
/// retry together.
pub fn backoff_seconds(failures: Int, jitter: Float) -> Int {
  let exponent = int.clamp(failures - 1, 0, 20)
  let base = int.min(60 * pow2(exponent), max_backoff_seconds)
  base / 2 + float.round(int.to_float(base / 2) *. clamp(jitter))
}

pub const max_backoff_seconds = 21_600

fn pow2(n: Int) -> Int {
  case n {
    0 -> 1
    _ -> 2 * pow2(n - 1)
  }
}

fn clamp(x: Float) -> Float {
  float.clamp(x, 0.0, 1.0)
}

fn leased(now: Timestamp, row: Domain) -> Bool {
  case row.lease_until {
    Some(until) -> in_future(now, until)
    None -> False
  }
}

/// `at` is still in the future.
fn in_future(now: Timestamp, at: Timestamp) -> Bool {
  timestamp.compare(at, now) == order.Gt
}

fn covered_by_platform(row: Domain, platform_domain: Option(String)) -> Bool {
  case row.kind, platform_domain {
    Custom, Some(platform) -> names.covered_by_wildcard(row.domain, platform)
    _, _ -> False
  }
}
