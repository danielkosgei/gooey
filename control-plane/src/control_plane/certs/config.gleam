//// Configuration for certificate issuance (docs/edge-tls.md), read from
//// the environment. Issuance is off unless `GOOEY_CERT_SEAL_KEY` is set:
//// without a key to seal private keys with, nothing can be stored.

import envoy
import gleam/bit_array
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// Let's Encrypt's staging directory - the default everywhere but the
/// final production check (real rate limits apply only to production).
pub const staging_directory = "https://acme-staging-v02.api.letsencrypt.org/directory"

pub const production_directory = "https://acme-v02.api.letsencrypt.org/directory"

/// How the ACME server's own HTTPS certificate is checked.
pub type Trust {
  /// The OS trust store (Let's Encrypt staging and production).
  SystemTrust
  /// A PEM bundle - Pebble's test CA.
  CaBundle(path: String)
}

pub type Dns01 {
  /// Cloudflare's API, for the platform wildcard.
  Cloudflare(api_token: String, zone_id: String)
  /// Pebble's challenge test server (`pebble-challtestsrv`), for tests.
  ChallTestSrv(management_url: String)
}

pub type Config {
  Config(
    directory_url: String,
    /// Where `renew --dry-run` orders from: real orders against real
    /// validation, but a certificate nobody serves - so never production
    /// (its rate limits are for certificates that are used).
    dry_run_directory: String,
    trust: Trust,
    /// Contact addresses for the ACME account.
    contact: List(String),
    /// 32 bytes; seals certificate and account keys at rest.
    seal_key: BitArray,
    /// The edge's public addresses: a domain is only ordered once it
    /// resolves to one of them. Empty skips the check.
    edge_addresses: List(String),
    /// `host:port` of the DNS server for the pre-checks (tests point it at
    /// Pebble's); the system resolver when unset.
    nameserver: Option(#(String, Int)),
    /// CAA issuer identifiers that mean "our CA" (`letsencrypt.org`).
    caa_identifiers: List(String),
    /// `gooey.app`: its wildcard is obtained with DNS-01, and names under
    /// it are served from that one certificate.
    platform_domain: Option(String),
    dns01: Option(Dns01),
    /// How long to let a new TXT record reach the provider's nameservers
    /// before asking the CA to look at it.
    dns01_propagation_ms: Int,
    /// How often the renewal scheduler looks for work.
    scan_interval_ms: Int,
    /// One order's time limit, and how often to poll the CA meanwhile.
    order_timeout_ms: Int,
    poll_ms: Int,
    /// How long an issuer holds a domain's lease.
    lease_seconds: Int,
  )
}

pub type ConfigError {
  Disabled
  Invalid(String)
}

pub fn from_env() -> Result(Config, ConfigError) {
  use seal <- result.try(case envoy.get("GOOEY_CERT_SEAL_KEY") {
    Error(Nil) -> Error(Disabled)
    Ok(encoded) ->
      case bit_array.base64_decode(string.trim(encoded)) {
        Ok(key) ->
          case bit_array.byte_size(key) {
            32 -> Ok(key)
            _ -> Error(Invalid("GOOEY_CERT_SEAL_KEY must be 32 bytes, base64"))
          }
        Error(Nil) -> Error(Invalid("GOOEY_CERT_SEAL_KEY is not base64"))
      }
  })
  use nameserver <- result.try(case envoy.get("GOOEY_DNS_SERVER") {
    Error(Nil) -> Ok(None)
    Ok(value) ->
      parse_host_port(value)
      |> result.map(Some)
      |> result.replace_error(Invalid("GOOEY_DNS_SERVER must be host:port"))
  })
  let directory_url = env_or("GOOEY_ACME_DIRECTORY", staging_directory)
  Ok(Config(
    directory_url:,
    dry_run_directory: env_or(
      "GOOEY_ACME_DRY_RUN_DIRECTORY",
      dry_run_default(directory_url),
    ),
    trust: case envoy.get("GOOEY_ACME_CA_BUNDLE") {
      Ok(path) -> CaBundle(path)
      Error(Nil) -> SystemTrust
    },
    contact: list_env("GOOEY_ACME_CONTACT"),
    seal_key: seal,
    edge_addresses: list_env("GOOEY_EDGE_ADDRESSES"),
    nameserver:,
    caa_identifiers: case list_env("GOOEY_ACME_CAA_IDENTIFIERS") {
      [] -> ["letsencrypt.org"]
      ids -> ids
    },
    platform_domain: envoy.get("GOOEY_PLATFORM_DOMAIN") |> option.from_result,
    dns01: dns01_from_env(),
    dns01_propagation_ms: int_env("GOOEY_DNS01_PROPAGATION_MS", 15_000),
    scan_interval_ms: int_env("GOOEY_CERT_SCAN_INTERVAL_MS", 3_600_000),
    order_timeout_ms: int_env("GOOEY_ACME_ORDER_TIMEOUT_MS", 300_000),
    poll_ms: int_env("GOOEY_ACME_POLL_MS", 2000),
    lease_seconds: int_env("GOOEY_CERT_LEASE_SECONDS", 600),
  ))
}

fn dry_run_default(directory_url: String) -> String {
  case directory_url == production_directory {
    True -> staging_directory
    False -> directory_url
  }
}

fn dns01_from_env() -> Option(Dns01) {
  case
    envoy.get("GOOEY_CLOUDFLARE_API_TOKEN"),
    envoy.get("GOOEY_CLOUDFLARE_ZONE_ID")
  {
    Ok(token), Ok(zone) -> Some(Cloudflare(token, zone))
    _, _ ->
      case envoy.get("GOOEY_CHALLTESTSRV_URL") {
        Ok(url) -> Some(ChallTestSrv(url))
        Error(Nil) -> None
      }
  }
}

fn env_or(name: String, default: String) -> String {
  envoy.get(name) |> result.unwrap(default)
}

fn int_env(name: String, default: Int) -> Int {
  envoy.get(name) |> result.try(int.parse) |> result.unwrap(default)
}

fn list_env(name: String) -> List(String) {
  case envoy.get(name) {
    Error(Nil) -> []
    Ok(value) ->
      string.split(value, ",")
      |> list.map(string.trim)
      |> list.filter(fn(s) { s != "" })
  }
}

pub fn parse_host_port(value: String) -> Result(#(String, Int), Nil) {
  use #(host, port) <- result.try(string.split_once(string.trim(value), ":"))
  use port <- result.try(int.parse(port))
  Ok(#(host, port))
}
