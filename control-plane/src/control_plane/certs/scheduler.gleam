//// The renewal scheduler: every scan (hourly by default) it picks the
//// domains that need a certificate (`renewal.due`) and starts an issuer
//// for each - one process per domain, a few at a time. The domain's
//// database lease, not this process, is what keeps two control-plane
//// nodes from ordering for the same domain at once.

import control_plane/certs/config.{type Config}
import control_plane/certs/gateway
import control_plane/certs/issuer
import control_plane/certs/renewal
import control_plane/persistence/domains
import gleam/dict.{type Dict}
import gleam/erlang/process.{type Pid, type Subject}
import gleam/list
import gleam/option.{Some}
import gleam/otp/actor
import gleam/set
import gleam/time/timestamp
import pog

pub type Message {
  /// Look for work now.
  Scan
  /// The periodic scan: `Scan`, and the next `Tick` in
  /// `scan_interval_ms`.
  Tick
  Finished(domain: String, result: Result(issuer.Outcome, String))
  WorkerDown(process.Down)
}

/// At most this many orders in flight from one control-plane node.
const max_in_flight = 4

/// The first scan waits this long: the database pool connects
/// asynchronously at boot.
const first_scan_delay_ms = 5000

type State {
  State(
    self: Subject(Message),
    db: pog.Connection,
    config: Config,
    /// Issuer process -> its domain.
    workers: Dict(Pid, String),
    /// The last scan found more due than it had room for: look again as
    /// soon as an issuer finishes rather than at the next tick.
    backlog: Bool,
  )
}

pub fn start(
  db_pool: process.Name(pog.Message),
  config: Config,
  name: process.Name(Message),
) -> actor.StartResult(Subject(Message)) {
  actor.new_with_initialiser(5000, fn(self) {
    process.send_after(self, first_scan_delay_ms, Tick)
    actor.initialised(State(
      self:,
      db: pog.named_connection(db_pool),
      config:,
      workers: dict.new(),
      backlog: False,
    ))
    |> actor.selecting(
      process.new_selector()
      |> process.select(self)
      |> process.select_monitors(WorkerDown),
    )
    |> actor.returning(self)
    |> Ok
  })
  |> actor.on_message(handle)
  |> actor.named(name)
  |> actor.start
}

fn handle(state: State, message: Message) -> actor.Next(State, Message) {
  case message {
    Scan -> actor.continue(scan(state))
    Tick -> {
      process.send_after(state.self, state.config.scan_interval_ms, Tick)
      actor.continue(scan(state))
    }
    Finished(domain, result) -> {
      report(domain, result)
      actor.continue(state)
    }
    WorkerDown(process.ProcessDown(pid:, reason:, ..)) -> {
      case reason, dict.get(state.workers, pid) {
        process.Normal, _ | _, Error(Nil) -> Nil
        _, Ok(domain) ->
          log_warning(
            "certificate issuer for "
            <> domain
            <> " crashed: "
            <> inspect(reason),
          )
      }
      case state.backlog {
        True -> process.send(state.self, Scan)
        False -> Nil
      }
      actor.continue(State(..state, workers: dict.delete(state.workers, pid)))
    }
    WorkerDown(_) -> actor.continue(state)
  }
}

fn scan(state: State) -> State {
  ensure_platform_wildcard(state)
  case domains.list_all(state.db) {
    Error(err) -> {
      log_warning("certificate scan: cannot list domains: " <> inspect(err))
      state
    }
    Ok(rows) -> {
      let busy = dict.values(state.workers) |> set.from_list
      let room = max_in_flight - dict.size(state.workers)
      let waiting =
        renewal.due(timestamp.system_time(), rows, state.config.platform_domain)
        |> list.filter(fn(row) { !set.contains(busy, row.domain) })
      list.take(waiting, room)
      |> list.fold(
        State(..state, backlog: list.length(waiting) > room),
        fn(state, row) { start_issuer(state, row.domain) },
      )
    }
  }
}

fn start_issuer(state: State, domain: String) -> State {
  let self = state.self
  let db = state.db
  let config = state.config
  let pid =
    process.spawn_unlinked(fn() {
      let deps =
        issuer.Deps(db:, config:, owner: lease_owner(), notify: gateway.notify)
      process.send(
        self,
        Finished(domain, issuer.run(deps, domain, issuer.Scheduled)),
      )
    })
  process.monitor(pid)
  State(..state, workers: dict.insert(state.workers, pid, domain))
}

/// With a platform domain and a DNS-01 provider, the platform wildcard is
/// one of the certificates to keep.
fn ensure_platform_wildcard(state: State) -> Nil {
  case state.config.platform_domain, state.config.dns01 {
    Some(platform), Some(_) -> {
      let _ = domains.attach_platform_wildcard(state.db, "*." <> platform)
      Nil
    }
    _, _ -> Nil
  }
}

fn report(domain: String, result: Result(issuer.Outcome, String)) -> Nil {
  case result {
    Ok(issuer.Issued(..)) -> log_info("certificate issued for " <> domain)
    Ok(issuer.DryRunPassed(..)) -> Nil
    Ok(issuer.Skipped(_)) -> Nil
    Error(reason) -> log_warning("certificate for " <> reason)
  }
}

@external(erlang, "control_plane_certs_glue", "owner")
fn lease_owner() -> String

@external(erlang, "control_plane_certs_glue", "log_info")
fn log_info(message: String) -> Nil

@external(erlang, "control_plane_certs_glue", "log_warning")
fn log_warning(message: String) -> Nil

@external(erlang, "control_plane_certs_glue", "inspect")
fn inspect(term: a) -> String
