//// Checks made before ordering, so a domain that can't succeed doesn't
//// burn the CA's failed-validation allowance: the name must already
//// resolve to the edge (HTTP-01 is answered there), and no CAA record may
//// forbid our CA.

import control_plane/certs/config.{type Config}
import control_plane/certs/names
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string

pub type Problem {
  /// The name doesn't resolve, or resolves somewhere other than the edge.
  NotPointed(String)
  /// A CAA record names other CAs only.
  CaaForbids(String)
}

/// `http01`: whether validation will be HTTP-01 (so the name itself must
/// reach the edge). A DNS-01 name only needs the CAA check.
pub fn check(
  config: Config,
  domain: String,
  http01: Bool,
) -> Result(Nil, Problem) {
  let wildcard = names.is_wildcard(domain)
  let base = case domain {
    "*." <> rest -> rest
    _ -> domain
  }
  let nameserver = nameserver_term(config.nameserver)
  let pointed = case http01, config.edge_addresses {
    False, _ | _, [] -> Ok(Nil)
    True, edges ->
      case resolve(base, nameserver) {
        [] ->
          Error(NotPointed(
            base
            <> " doesn't resolve yet - point it at "
            <> string.join(edges, ", "),
          ))
        addresses ->
          case list.filter(addresses, fn(a) { !list.contains(edges, a) }) {
            [] -> Ok(Nil)
            elsewhere ->
              Error(NotPointed(
                base
                <> " resolves to "
                <> string.join(elsewhere, ", ")
                <> ", not only the edge ("
                <> string.join(edges, ", ")
                <> ")",
              ))
          }
      }
  }
  case pointed {
    Error(problem) -> Error(problem)
    Ok(Nil) ->
      case caa_allows(base, wildcard, config.caa_identifiers, nameserver) {
        Ok(Nil) -> Ok(Nil)
        Error(reason) -> Error(CaaForbids(reason))
      }
  }
}

type Nameserver

fn nameserver_term(nameserver: Option(#(String, Int))) -> Nameserver {
  case nameserver {
    Some(host_port) -> coerce(host_port)
    None -> default_atom()
  }
}

@external(erlang, "control_plane_certs_glue", "default_atom")
fn default_atom() -> Nameserver

@external(erlang, "control_plane_certs_glue", "identity")
fn coerce(value: a) -> Nameserver

@external(erlang, "control_plane_certs_ffi", "resolve")
fn resolve(name: String, nameserver: Nameserver) -> List(String)

@external(erlang, "control_plane_certs_ffi", "caa_allows")
fn caa_allows(
  name: String,
  wildcard: Bool,
  ca_ids: List(String),
  nameserver: Nameserver,
) -> Result(Nil, String)
