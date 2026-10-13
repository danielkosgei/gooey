//// The renewal picker against a fake clock: every decision takes `now`
//// as an argument, so these move time by hand instead of waiting for it.

import control_plane/certs/renewal
import control_plane/persistence/domains.{
  type Domain, Custom, Domain, IssueFailed, Issued, PlatformWildcard,
}
import gleam/list
import gleam/option.{None, Some}
import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}

const day = 86_400

fn at(seconds: Int) -> Timestamp {
  timestamp.from_unix_seconds(seconds)
}

/// 2026-10-10T00:00:00Z
const t0 = 1_791_590_400

fn fresh(name: String) -> Domain {
  Domain(
    domain: name,
    app_id: None,
    kind: Custom,
    target_port: 8080,
    status: domains.AwaitingDns,
    cert_chain_pem: None,
    cert_key_sealed: None,
    not_before: None,
    not_after: None,
    renew_after: None,
    last_error: None,
    failures: 0,
    next_attempt_at: at(t0),
    lease_owner: None,
    lease_until: None,
  )
}

/// A 90-day certificate issued at t0, renewal set the default way.
fn issued(name: String) -> Domain {
  let not_before = at(t0)
  let not_after = at(t0 + 90 * day)
  let renew_after =
    renewal.renew_after(at(t0), not_before, not_after, None, 0.5)
  Domain(
    ..fresh(name),
    status: Issued,
    cert_chain_pem: Some("-----BEGIN CERTIFICATE-----"),
    cert_key_sealed: Some(<<1>>),
    not_before: Some(not_before),
    not_after: Some(not_after),
    renew_after: Some(renew_after),
    next_attempt_at: renew_after,
  )
}

fn names(rows: List(Domain)) -> List(String) {
  list.map(rows, fn(r) { r.domain })
}

pub fn a_domain_without_a_certificate_is_due_at_once_test() {
  assert names(renewal.due(at(t0), [fresh("a.example.com")], None))
    == ["a.example.com"]
}

pub fn a_new_certificate_is_renewed_two_thirds_into_its_life_test() {
  let row = issued("a.example.com")
  assert row.renew_after == Some(at(t0 + 60 * day))
  assert renewal.due(at(t0 + 59 * day), [row], None) == []
  assert renewal.due(at(t0 + 60 * day - 1), [row], None) == []
  assert names(renewal.due(at(t0 + 60 * day), [row], None)) == ["a.example.com"]
  assert names(renewal.due(at(t0 + 89 * day), [row], None)) == ["a.example.com"]
}

pub fn the_cas_renewal_window_wins_over_the_default_test() {
  let window = #(t0 + 50 * day, t0 + 52 * day)
  let start =
    renewal.renew_after(at(t0), at(t0), at(t0 + 90 * day), Some(window), 0.0)
  let end =
    renewal.renew_after(at(t0), at(t0), at(t0 + 90 * day), Some(window), 1.0)
  let middle =
    renewal.renew_after(at(t0), at(t0), at(t0 + 90 * day), Some(window), 0.5)
  assert start == at(t0 + 50 * day)
  assert end == at(t0 + 52 * day)
  assert middle == at(t0 + 51 * day)
}

pub fn a_window_already_open_means_renew_now_test() {
  // The CA moved the window earlier (say, it's revoking the
  // certificate): renewal is due immediately, not at a past time.
  let now = at(t0 + 40 * day)
  let window = #(t0 + 10 * day, t0 + 11 * day)
  assert renewal.renew_after(now, at(t0), at(t0 + 90 * day), Some(window), 0.3)
    == now
}

pub fn backoff_holds_a_failing_domain_back_test() {
  let row =
    Domain(
      ..fresh("a.example.com"),
      status: IssueFailed,
      failures: 3,
      next_attempt_at: at(t0 + 300),
    )
  assert renewal.due(at(t0 + 299), [row], None) == []
  assert names(renewal.due(at(t0 + 300), [row], None)) == ["a.example.com"]
}

pub fn backoff_doubles_with_jitter_and_is_capped_test() {
  // Jitter spreads each wait over its upper half.
  assert renewal.backoff_seconds(1, 0.0) == 30
  assert renewal.backoff_seconds(1, 1.0) == 60
  assert renewal.backoff_seconds(2, 1.0) == 120
  assert renewal.backoff_seconds(3, 0.5) == 180
  assert renewal.backoff_seconds(4, 1.0) == 480
  assert renewal.backoff_seconds(50, 1.0) == renewal.max_backoff_seconds
  assert renewal.backoff_seconds(50, 0.0) == renewal.max_backoff_seconds / 2
  // Out-of-range jitter is clamped rather than trusted.
  assert renewal.backoff_seconds(1, 7.0) == 60
}

pub fn a_leased_domain_is_left_to_its_issuer_test() {
  let row =
    Domain(
      ..fresh("a.example.com"),
      lease_owner: Some("other@node"),
      lease_until: Some(at(t0 + 600)),
    )
  assert renewal.due(at(t0 + 10), [row], None) == []
  // An expired lease belongs to an issuer that died: fair game.
  assert names(renewal.due(at(t0 + 601), [row], None)) == ["a.example.com"]
}

pub fn still_due_ignores_the_lease_but_not_a_fresh_renewal_test() {
  let leased =
    Domain(
      ..fresh("a.example.com"),
      lease_owner: Some("me"),
      lease_until: Some(at(t0 + 600)),
    )
  assert renewal.still_due(at(t0 + 10), leased)
  // Someone else renewed it between the scan and our lease.
  assert !renewal.still_due(at(t0 + 10), issued("a.example.com"))
}

pub fn names_under_the_platform_domain_use_its_wildcard_test() {
  let wildcard =
    Domain(..fresh("*.gooey.app"), kind: PlatformWildcard, target_port: 0)
  let rows = [
    fresh("shop.gooey.app"),
    fresh("deep.shop.gooey.app"),
    fresh("shop.example.com"),
    wildcard,
  ]
  assert names(renewal.due(at(t0), rows, Some("gooey.app")))
    == ["deep.shop.gooey.app", "shop.example.com", "*.gooey.app"]
  // Without a platform domain nothing is special.
  assert list.length(renewal.due(at(t0), rows, None)) == 4
}

pub fn renewal_time_is_never_before_issuance_test() {
  let row = issued("a.example.com")
  let assert Some(renew_after) = row.renew_after
  let assert Some(not_after) = row.not_after
  let margin = timestamp.difference(renew_after, not_after)
  assert duration.to_seconds(margin) == 30.0 *. 86_400.0
}
