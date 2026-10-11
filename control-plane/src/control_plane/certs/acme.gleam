//// Typed access to the ACME client (`control_plane_acme_ffi.erl`, a thin
//// RFC 8555 + ARI client) - see that module for the protocol details.

import control_plane/certs/config.{type Trust, CaBundle, SystemTrust}
import gleam/dynamic.{type Dynamic}

/// An open directory with a registered account.
pub type Session

/// A new P-256 private key, DER-encoded.
@external(erlang, "control_plane_acme_ffi", "generate_key_der")
pub fn generate_key() -> BitArray

/// Opens the directory and registers the account for `account_key` - or
/// finds it again: registering a known key is idempotent. Returns the
/// session and the account's URL.
pub fn open(
  directory_url: String,
  trust: Trust,
  account_key: BitArray,
  contact: List(String),
) -> Result(#(Session, String), String) {
  ffi_open(directory_url, trust_term(trust), account_key, contact)
}

pub type ChallengeType {
  Http01
  Dns01
}

/// Makes a challenge answerable (`present`) and undoes it (`cleanup`):
/// `value` is the key authorization for HTTP-01 (served at
/// `/.well-known/acme-challenge/<token>`), the TXT record value for
/// DNS-01 (at `_acme-challenge.<domain>`).
pub type Challenger {
  Challenger(
    present: fn(ChallengeType, String, String, String) -> Result(Nil, String),
    cleanup: fn(ChallengeType, String, String, String) -> Nil,
  )
}

/// One order for `domains`, start to finish: the PEM chain (leaf first)
/// and the new certificate's private key (DER), already checked against
/// each other and the domains.
pub fn obtain(
  session: Session,
  domains: List(String),
  challenger: Challenger,
  poll_ms: Int,
  timeout_ms: Int,
) -> Result(#(String, BitArray), String) {
  ffi_obtain(
    session,
    domains,
    fn(kind, domain, token, value) {
      challenger.present(challenge_type(kind), domain, token, value)
    },
    fn(kind, domain, token, value) {
      challenger.cleanup(challenge_type(kind), domain, token, value)
    },
    poll_ms,
    timeout_ms,
  )
}

/// The CA's suggested renewal window (ACME Renewal Info), as Unix
/// seconds. `Error` when the CA doesn't offer it.
pub fn renewal_window(
  session: Session,
  chain_pem: String,
) -> Result(#(Int, Int), Dynamic) {
  ffi_renewal_window(session, chain_pem)
}

/// Validity (Unix seconds) and DNS names of a chain's leaf certificate.
@external(erlang, "control_plane_acme_ffi", "certificate_info")
pub fn certificate_info(
  chain_pem: String,
) -> Result(#(Int, Int, List(String)), String)

fn challenge_type(kind: String) -> ChallengeType {
  case kind {
    "dns-01" -> Dns01
    _ -> Http01
  }
}

fn trust_term(trust: Trust) -> Dynamic {
  case trust {
    SystemTrust -> atom_default()
    CaBundle(path) -> to_dynamic(path)
  }
}

@external(erlang, "control_plane_certs_glue", "default_atom")
fn atom_default() -> Dynamic

@external(erlang, "control_plane_certs_glue", "identity")
fn to_dynamic(value: a) -> Dynamic

@external(erlang, "control_plane_acme_ffi", "open_account")
fn ffi_open(
  directory_url: String,
  trust: Dynamic,
  account_key: BitArray,
  contact: List(String),
) -> Result(#(Session, String), String)

@external(erlang, "control_plane_acme_ffi", "obtain")
fn ffi_obtain(
  session: Session,
  domains: List(String),
  present: fn(String, String, String, String) -> Result(Nil, String),
  cleanup: fn(String, String, String, String) -> Nil,
  poll_ms: Int,
  timeout_ms: Int,
) -> Result(#(String, BitArray), String)

@external(erlang, "control_plane_acme_ffi", "renewal_window")
fn ffi_renewal_window(
  session: Session,
  chain_pem: String,
) -> Result(#(Int, Int), Dynamic)
