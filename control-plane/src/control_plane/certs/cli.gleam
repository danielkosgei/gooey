//// Operator commands for app domains and their certificates:
////
////     gleam run -m control_plane/certs/cli -- list
////     gleam run -m control_plane/certs/cli -- attach <domain> <app id> [port]
////     gleam run -m control_plane/certs/cli -- detach <domain>
////     gleam run -m control_plane/certs/cli -- renew <domain> --dry-run
////     gleam run -m control_plane/certs/cli -- renew <domain>
////
//// `renew --dry-run` does a real order against the dry-run directory
//// (staging, never production), with real validation, and throws the
//// certificate away - the domain is left exactly as it was. `renew`
//// without it replaces the certificate now; the edges pick it up from the
//// running control plane's gateway within its resync interval.
////
//// Same environment as the control plane (`DATABASE_URL`,
//// `GOOEY_CERT_SEAL_KEY`, `GOOEY_ACME_*` - see docs/edge-tls.md).

import control_plane/certs/config
import control_plane/certs/issuer
import control_plane/certs/names
import control_plane/persistence/db
import control_plane/persistence/domains
import control_plane/persistence/ids
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleam/time/calendar
import gleam/time/timestamp.{type Timestamp}
import pog
import youid/uuid

pub fn main() -> Nil {
  case run(arguments()) {
    Ok(output) -> io.println(output)
    Error(reason) -> {
      io.println_error("error: " <> reason)
      halt(1)
    }
  }
}

pub fn run(args: List(String)) -> Result(String, String) {
  case args {
    ["list"] -> with_db(list_domains)
    ["attach", domain, app_id] -> attach(domain, app_id, "8080")
    ["attach", domain, app_id, port] -> attach(domain, app_id, port)
    ["detach", domain] ->
      with_db(fn(db) {
        use domain <- normalized(domain)
        case domains.detach(db, domain) {
          Ok(Nil) -> Ok("detached " <> domain)
          Error(err) -> Error(string.inspect(err))
        }
      })
    ["renew", domain, "--dry-run"] | ["renew", "--dry-run", domain] ->
      renew(domain, issuer.DryRun)
    ["renew", domain] -> renew(domain, issuer.Forced)
    _ -> Error(usage)
  }
}

const usage = "usage: list | attach <domain> <app id> [port] | detach <domain> | renew <domain> [--dry-run]"

fn attach(
  domain: String,
  app_id: String,
  port: String,
) -> Result(String, String) {
  use domain <- normalized(domain)
  case uuid.from_string(app_id), int.parse(port) {
    Ok(app), Ok(port) ->
      with_db(fn(db) {
        case domains.attach(db, domain, ids.ApplicationId(app), port) {
          Ok(_) ->
            Ok(
              "attached "
              <> domain
              <> " - point its A/AAAA records at the edge; a certificate follows within a scan interval",
            )
          Error(err) -> Error(string.inspect(err))
        }
      })
    Error(Nil), _ -> Error("not an app id: " <> app_id)
    _, Error(Nil) -> Error("not a port: " <> port)
  }
}

fn renew(domain: String, mode: issuer.Mode) -> Result(String, String) {
  use domain <- normalized(domain)
  case config.from_env() {
    Error(config.Disabled) ->
      Error("certificates are disabled: GOOEY_CERT_SEAL_KEY is not set")
    Error(config.Invalid(reason)) -> Error(reason)
    Ok(config) ->
      with_db(fn(db) {
        let deps =
          issuer.Deps(db:, config:, owner: lease_owner(), notify: fn(_) { Nil })
        case issuer.run(deps, domain, mode) {
          Ok(issuer.DryRunPassed(domain:, not_after:, names:)) ->
            Ok(
              "dry run passed for "
              <> domain
              <> ": "
              <> config.dry_run_directory
              <> " issued a certificate for "
              <> string.join(names, ", ")
              <> " valid until "
              <> show_time(not_after)
              <> " (discarded; nothing changed)",
            )
          Ok(issuer.Issued(domain:, not_after:)) ->
            Ok("renewed " <> domain <> ": valid until " <> show_time(not_after))
          Ok(issuer.Skipped(reason)) -> Error(reason)
          Error(reason) -> Error(reason)
        }
      })
  }
}

fn list_domains(db: pog.Connection) -> Result(String, String) {
  case domains.list_all(db) {
    Error(err) -> Error(string.inspect(err))
    Ok([]) -> Ok("no domains attached")
    Ok(rows) ->
      Ok(
        list.map(rows, fn(row) {
          string.join(
            [
              row.domain,
              domains.status_name(row.status),
              case row.not_after {
                Some(t) -> "valid until " <> show_time(t)
                None -> "no certificate"
              },
              option.unwrap(row.last_error, ""),
            ],
            "  ",
          )
          |> string.trim_end
        })
        |> string.join("\n"),
      )
  }
}

fn normalized(
  domain: String,
  then: fn(String) -> Result(String, String),
) -> Result(String, String) {
  case names.normalize(domain) {
    Ok(name) -> then(name)
    Error(reason) -> Error(domain <> ": " <> reason)
  }
}

fn with_db(
  run: fn(pog.Connection) -> Result(String, String),
) -> Result(String, String) {
  case
    db.start_stoppable(db.config_from_env(process.new_name("certs_cli_db")))
  {
    Ok(#(conn, pool)) -> {
      let result = run(conn)
      db.stop(pool)
      result
    }
    Error(err) ->
      Error("cannot connect to the database: " <> string.inspect(err))
  }
}

fn show_time(t: Timestamp) -> String {
  timestamp.to_rfc3339(t, calendar.utc_offset)
}

@external(erlang, "control_plane_certs_glue", "arguments")
fn arguments() -> List(String)

@external(erlang, "control_plane_certs_glue", "owner")
fn lease_owner() -> String

@external(erlang, "erlang", "halt")
fn halt(status: Int) -> Nil
