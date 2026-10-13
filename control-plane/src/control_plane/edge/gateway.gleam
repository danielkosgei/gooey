//// The edges' window onto the control plane (docs/edge-tls.md §Edges,
//// docs/edge-routing.md §Keeping the table current). Registered as
//// `gooey_edge_gateway` so edge nodes - a separate release, connected over
//// distributed Erlang - can reach it by name; the wire format is in
//// `control_plane_edge_gateway_ffi.erl`.
////
//// An edge subscribes and gets a snapshot - every certificate (unsealed),
//// every live HTTP-01 answer, the routing table - then a push for each
//// change after it. That is how a renewed certificate, or an instance that
//// became ready, reaches the edges without a restart and without anyone
//// polling.
////
//// **Routing** is derived, not event-sourced: the gateway keeps the last
//// view it sent (`edge/routing`), and whenever something may have changed
//// it re-reads the database, builds the new view, and sends the
//// difference - a route's whole target list at the next sequence number,
//// hosts added or removed. Two things make it come right:
////
////   - what rings the bell (`persistence/routing_signal`: every instance
////     and domain change) only says "look again" - debounced, so a deploy's
////     burst of changes is one look; and
////   - it also looks every `resync_ms` and then sends every subscribed edge
////     the full table, so a missed bell, a lost message or an edge that
////     missed an update is repaired within that interval.

import control_plane/certs/sealed
import control_plane/edge/event.{type EdgeEvent}
import control_plane/edge/routing.{type Resolve, type View}
import control_plane/persistence/acme as acme_store
import control_plane/persistence/domains
import control_plane/persistence/routing as routing_store
import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/erlang/process.{type Pid, type Subject}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/result
import pog

pub type Message {
  /// Something every subscribed edge should know (see `notify`).
  Notify(EdgeEvent)
  FromEdge(Dynamic)
  EdgeDown(process.Down)
  /// Look at everything again, and send every edge the whole routing table.
  Resync
  /// Look at the routing data now (after the debounce).
  Refresh
  /// Answer the edges that subscribed while the database couldn't be read.
  AnswerWaiting
}

/// How soon to try again for an edge that has to wait (the database pool
/// usually just hasn't connected yet).
const waiting_retry_ms = 200

/// How long after the first doorbell ring the gateway looks - long enough
/// for the other changes of the same deploy to land.
const debounce_ms = 50

pub type Deps {
  Deps(
    db_pool: process.Name(pog.Message),
    /// Unseals certificate keys; without it no certificates are pushed.
    seal_key: Option(BitArray),
    /// Where an instance can be reached.
    resolve: Resolve,
    /// How often to resync from the database (see the module doc).
    resync_ms: Int,
  )
}

type EdgeRequest {
  Subscribe(edge: Pid)
  Challenge(reply: Pid, ref: Dynamic, token: String)
  RoutesChanged
  Unknown
}

type State {
  State(
    deps: Deps,
    self: Subject(Message),
    db: pog.Connection,
    subscribers: Dict(Pid, process.Monitor),
    /// Domain -> the chain the edges were last told about.
    pushed: Dict(String, String),
    /// Changes whenever this process starts (see `event`).
    epoch: Int,
    /// The routing view the edges have, once it has been read.
    view: Option(View),
    /// Per route: the sequence number of the last update sent.
    sequences: Dict(routing.Route, Int),
    hosts_sequence: Int,
    refresh_pending: Bool,
    /// Edges that subscribed when no truthful snapshot could be made.
    waiting: List(Pid),
  )
}

/// The registered name: fixed, since other nodes address it.
@external(erlang, "control_plane_edge_gateway_ffi", "name")
pub fn name() -> process.Name(Message)

pub fn start(deps: Deps) -> actor.StartResult(Subject(Message)) {
  actor.new_with_initialiser(5000, fn(self) {
    let selector =
      process.new_selector()
      |> process.select(self)
      |> process.select_monitors(EdgeDown)
      |> process.select_other(FromEdge)
    let db = pog.named_connection(deps.db_pool)
    process.send(self, Resync)
    actor.initialised(
      State(
        deps:,
        self:,
        db:,
        subscribers: dict.new(),
        pushed: dict.new(),
        epoch: epoch(),
        view: None,
        sequences: dict.new(),
        hosts_sequence: 0,
        refresh_pending: False,
        waiting: [],
      ),
    )
    |> actor.selecting(selector)
    |> actor.returning(self)
    |> Ok
  })
  |> actor.on_message(handle)
  |> actor.named(name())
  |> actor.start
}

/// Tells every subscribed edge. A no-op when the gateway isn't running
/// (it is restarting - edges resubscribe and get a fresh snapshot then).
pub fn notify(event: EdgeEvent) -> Nil {
  safe_send(name(), #(name(), Notify(event)))
}

@external(erlang, "control_plane_edge_gateway_ffi", "safe_send")
fn safe_send(name: process.Name(Message), message: a) -> Nil

fn handle(state: State, message: Message) -> actor.Next(State, Message) {
  case message {
    Notify(event) -> actor.continue(broadcast(state, event))
    Refresh -> actor.continue(refresh(State(..state, refresh_pending: False)))
    AnswerWaiting -> {
      let waiting = state.waiting
      list.fold(waiting, State(..state, waiting: []), subscribe)
      |> actor.continue
    }
    Resync -> {
      process.send_after(state.self, state.deps.resync_ms, Resync)
      let state = refresh(state)
      // The safety net: every edge gets the whole table, whatever it missed
      // - but only a table that has really been read: an empty one, from a
      // gateway that couldn't reach the database, would wipe theirs.
      case state.view {
        Some(_) -> send_routes_snapshot_to_all(state)
        None -> Nil
      }
      actor.continue(resync_certificates(state))
    }
    EdgeDown(process.ProcessDown(pid:, ..)) ->
      actor.continue(
        State(..state, subscribers: dict.delete(state.subscribers, pid)),
      )
    EdgeDown(_) -> actor.continue(state)
    FromEdge(raw) ->
      case decode(raw) {
        Subscribe(edge) -> actor.continue(subscribe(state, edge))
        RoutesChanged ->
          case state.refresh_pending {
            True -> actor.continue(state)
            False -> {
              process.send_after(state.self, debounce_ms, Refresh)
              actor.continue(State(..state, refresh_pending: True))
            }
          }
        Challenge(reply, ref, token) -> {
          let db = state.db
          process.spawn_unlinked(fn() {
            reply_challenge(reply, ref, challenge(db, token))
          })
          actor.continue(state)
        }
        Unknown -> actor.continue(state)
      }
  }
}

// -------------------------------------------------------------- routing

/// Reads the routing data, and tells the edges what differs from what they
/// have. If the database can't be read the edges keep what they have - the
/// absence of an answer is not "everything is gone".
fn refresh(state: State) -> State {
  case routing_store.load(state.db) {
    Error(_) -> state
    Ok(#(domain_rows, instance_rows)) -> {
      let new = routing.build(domain_rows, instance_rows, state.deps.resolve)
      let old = option.unwrap(state.view, routing.empty())
      routing.diff(old, new)
      |> list.fold(State(..state, view: Some(new)), apply_change)
    }
  }
}

fn apply_change(state: State, change: routing.Change) -> State {
  case change {
    routing.RouteSet(route:, targets:) -> {
      let sequence = next_sequence(state, route)
      let state =
        State(..state, sequences: dict.insert(state.sequences, route, sequence))
      broadcast(
        state,
        event.RouteChanged(state.epoch, route.0, route.1, sequence, targets),
      )
    }
    routing.RouteGone(route:) -> {
      let sequence = next_sequence(state, route)
      let state =
        State(..state, sequences: dict.insert(state.sequences, route, sequence))
      broadcast(state, event.RouteGone(state.epoch, route.0, route.1, sequence))
    }
    routing.HostsChanged(added:, removed:) -> {
      let sequence = state.hosts_sequence + 1
      broadcast(
        State(..state, hosts_sequence: sequence),
        event.HostsChanged(
          state.epoch,
          sequence,
          list.map(added, fn(h) { #(h.0, h.1.0, h.1.1) }),
          removed,
        ),
      )
    }
  }
}

fn next_sequence(state: State, route: routing.Route) -> Int {
  case dict.get(state.sequences, route) {
    Ok(n) -> n + 1
    Error(Nil) -> 1
  }
}

/// The whole table as the edges have it (or should): hosts, and routes with
/// the sequence of their last update.
fn routes_snapshot(state: State) -> EdgeEvent {
  let view = option.unwrap(state.view, routing.empty())
  event.RoutesSnapshot(
    state.epoch,
    dict.to_list(view.hosts)
      |> list.map(fn(h) { #(h.0, h.1.0, h.1.1) }),
    dict.to_list(view.routes)
      |> list.map(fn(r) {
        let sequence = dict.get(state.sequences, r.0) |> result.unwrap(0)
        #(r.0.0, r.0.1, sequence, r.1)
      }),
  )
}

fn send_routes_snapshot_to_all(state: State) -> Nil {
  let snapshot = routes_snapshot(state)
  dict.each(state.subscribers, fn(pid, _) { send_event(pid, snapshot) })
}

// ---------------------------------------------------------- broadcasting

fn broadcast(state: State, event: EdgeEvent) -> State {
  dict.each(state.subscribers, fn(pid, _) { send_event(pid, event) })
  let pushed = case event {
    event.CertIssued(domain:, chain_pem:, ..) ->
      dict.insert(state.pushed, domain, chain_pem)
    event.CertRemoved(domain:) -> dict.delete(state.pushed, domain)
    _ -> state.pushed
  }
  State(..state, pushed:)
}

/// An edge subscribes. The snapshot is built here, in the gateway itself,
/// rather than in a helper process: a push handled after it can't then be
/// overtaken by the (older) snapshot.
///
/// It is only sent if everything in it could be read. A snapshot *replaces*
/// what the edge has, so one made from a failed read - no routes, no
/// certificates - would take the edge's working table away. If the database
/// can't be read the gateway stays silent instead - the edge keeps what it
/// has - and answers as soon as it can (`AnswerWaiting`); an edge that
/// hears nothing for long enough subscribes again anyway.
fn subscribe(state: State, edge: Pid) -> State {
  let state = case state.view {
    Some(_) -> state
    None -> refresh(state)
  }
  case state.view, stored_certificates(state), challenges(state) {
    Some(_), Ok(certificates), Ok(live) -> {
      let subscribers = case dict.has_key(state.subscribers, edge) {
        True -> state.subscribers
        False -> dict.insert(state.subscribers, edge, process.monitor(edge))
      }
      send_snapshot(edge, certificates, live)
      send_event(edge, routes_snapshot(state))
      State(..state, subscribers:)
    }
    _, _, _ -> {
      // Remember the edge, and try again shortly.
      case list.contains(state.waiting, edge) {
        True -> state
        False -> {
          case state.waiting {
            [] -> {
              process.send_after(state.self, waiting_retry_ms, AnswerWaiting)
              Nil
            }
            _ -> Nil
          }
          State(..state, waiting: [edge, ..state.waiting])
        }
      }
    }
  }
}

// ---------------------------------------------------------- certificates

/// Compares the stored certificates with what the edges were last told, and
/// pushes the difference: certificates stored by another control-plane node
/// or by the CLI reach the edges at most `resync_ms` late (the local
/// issuer's `notify` reaches them at once).
fn resync_certificates(state: State) -> State {
  case stored_certificates(state) {
    // Database unreachable: say nothing rather than "everything's gone".
    Error(Nil) -> state
    Ok(current) -> {
      let state =
        list.fold(current, state, fn(state, cert) {
          let #(domain, chain, key) = cert
          case dict.get(state.pushed, domain) {
            Ok(known) if known == chain -> state
            _ -> broadcast(state, event.CertIssued(domain, chain, key))
          }
        })
      let live = list.map(current, fn(cert) { cert.0 })
      dict.keys(state.pushed)
      |> list.filter(fn(domain) { !list.contains(live, domain) })
      |> list.fold(state, fn(state, domain) {
        broadcast(state, event.CertRemoved(domain))
      })
    }
  }
}

fn stored_certificates(
  state: State,
) -> Result(List(#(String, String, BitArray)), Nil) {
  case state.deps.seal_key {
    None -> Ok([])
    Some(seal_key) ->
      case domains.list_all(state.db) {
        Error(_) -> Error(Nil)
        Ok(rows) ->
          Ok(
            list.filter_map(rows, fn(row) {
              case row.cert_chain_pem, row.cert_key_sealed {
                Some(chain), Some(key_sealed) ->
                  sealed.unseal(
                    seal_key,
                    key_sealed,
                    bit_array.from_string(row.domain),
                  )
                  |> result.map(fn(key) { #(row.domain, chain, key) })
                  |> result.replace_error(Nil)
                _, _ -> Error(Nil)
              }
            }),
          )
      }
  }
}

fn challenges(state: State) -> Result(List(#(String, String)), Nil) {
  case acme_store.live_challenges(state.db) {
    Ok(live) -> Ok(list.map(live, fn(c) { #(c.token, c.key_authorization) }))
    Error(_) -> Error(Nil)
  }
}

fn challenge(db: pog.Connection, token: String) -> Result(String, Nil) {
  acme_store.get_challenge(db, token)
  |> result.map(fn(c) { c.key_authorization })
  |> result.replace_error(Nil)
}

@external(erlang, "control_plane_edge_gateway_ffi", "epoch")
fn epoch() -> Int

@external(erlang, "control_plane_edge_gateway_ffi", "decode")
fn decode(raw: Dynamic) -> EdgeRequest

@external(erlang, "control_plane_edge_gateway_ffi", "send_snapshot")
fn send_snapshot(
  edge: Pid,
  certificates: List(#(String, String, BitArray)),
  challenges: List(#(String, String)),
) -> Nil

@external(erlang, "control_plane_edge_gateway_ffi", "send_event")
fn send_event(edge: Pid, event: EdgeEvent) -> Nil

@external(erlang, "control_plane_edge_gateway_ffi", "reply_challenge")
fn reply_challenge(reply: Pid, ref: Dynamic, result: Result(String, Nil)) -> Nil
