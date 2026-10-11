//// The edges' window onto the control plane (docs/edge-tls.md §Edges).
//// Registered as `gooey_edge_gateway` so edge nodes - a separate release,
//// connected over distributed Erlang - can reach it by name; the wire
//// format is in `control_plane_edge_gateway_ffi.erl`.
////
//// An edge subscribes and gets a snapshot (every certificate, unsealed,
//// and every live HTTP-01 answer), then a push for each change after it -
//// which is how a renewed certificate reaches the edges without a restart.
//// Edges also ask it where a host's requests go, and for a challenge
//// answer they don't have cached.

import control_plane/certs/edge_event.{type EdgeEvent}
import control_plane/certs/sealed
import control_plane/persistence/acme as acme_store
import control_plane/persistence/domains.{type Route}
import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/erlang/process.{type Pid, type Subject}
import gleam/int
import gleam/list
import gleam/option.{Some}
import gleam/otp/actor
import gleam/result
import gleam/string
import pog
import youid/uuid

pub type Message {
  /// Something every subscribed edge should know (see `notify`).
  Notify(EdgeEvent)
  FromEdge(Dynamic)
  EdgeDown(process.Down)
  /// Compare the stored certificates with what the edges were last told,
  /// and push the difference.
  Resync
}

/// Where a route's requests go: host and port.
pub type Upstream =
  fn(Route) -> #(String, Int)

pub type Deps {
  Deps(
    db_pool: process.Name(pog.Message),
    seal_key: BitArray,
    upstream: Upstream,
    /// How often to resync from the database: certificates stored by
    /// another control-plane node or by the CLI reach the edges at most
    /// this late (the local issuer's `notify` reaches them at once).
    resync_ms: Int,
  )
}

type EdgeRequest {
  Subscribe(edge: Pid)
  Route(reply: Pid, ref: Dynamic, host: String)
  Challenge(reply: Pid, ref: Dynamic, token: String)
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
    actor.initialised(State(
      deps:,
      self:,
      db:,
      subscribers: dict.new(),
      pushed: dict.new(),
    ))
    |> actor.selecting(selector)
    |> actor.returning(self)
    |> Ok
  })
  |> actor.on_message(handle)
  |> actor.named(name())
  |> actor.start
}

/// Tells every subscribed edge. A no-op when the gateway isn't running
/// (certificates disabled, or it is restarting - edges resubscribe and
/// get a fresh snapshot then).
pub fn notify(event: EdgeEvent) -> Nil {
  safe_send(name(), #(name(), Notify(event)))
}

@external(erlang, "control_plane_edge_gateway_ffi", "safe_send")
fn safe_send(name: process.Name(Message), message: a) -> Nil

fn handle(state: State, message: Message) -> actor.Next(State, Message) {
  case message {
    Notify(event) -> actor.continue(broadcast(state, event))
    Resync -> {
      process.send_after(state.self, state.deps.resync_ms, Resync)
      actor.continue(resync(state))
    }
    EdgeDown(process.ProcessDown(pid:, ..)) ->
      actor.continue(
        State(..state, subscribers: dict.delete(state.subscribers, pid)),
      )
    EdgeDown(_) -> actor.continue(state)
    FromEdge(raw) ->
      case decode(raw) {
        Subscribe(edge) -> actor.continue(subscribe(state, edge))
        Route(reply, ref, host) -> {
          let db = state.db
          let upstream = state.deps.upstream
          process.spawn_unlinked(fn() {
            reply_route(reply, ref, route(db, upstream, host))
          })
          actor.continue(state)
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

fn broadcast(state: State, event: EdgeEvent) -> State {
  dict.each(state.subscribers, fn(pid, _) { send_event(pid, event) })
  let pushed = case event {
    edge_event.CertIssued(domain:, chain_pem:, ..) ->
      dict.insert(state.pushed, domain, chain_pem)
    edge_event.CertRemoved(domain:) -> dict.delete(state.pushed, domain)
    _ -> state.pushed
  }
  State(..state, pushed:)
}

fn resync(state: State) -> State {
  case stored_certificates(state) {
    // Database unreachable: say nothing rather than "everything's gone".
    Error(Nil) -> state
    Ok(current) -> {
      let state =
        list.fold(current, state, fn(state, cert) {
          let #(domain, chain, key) = cert
          case dict.get(state.pushed, domain) {
            Ok(known) if known == chain -> state
            _ -> broadcast(state, edge_event.CertIssued(domain, chain, key))
          }
        })
      let live = list.map(current, fn(cert) { cert.0 })
      dict.keys(state.pushed)
      |> list.filter(fn(domain) { !list.contains(live, domain) })
      |> list.fold(state, fn(state, domain) {
        broadcast(state, edge_event.CertRemoved(domain))
      })
    }
  }
}

/// The snapshot is built here, in the gateway itself, rather than in a
/// helper process: a push handled after it can't then be overtaken by
/// the (older) snapshot.
fn subscribe(state: State, edge: Pid) -> State {
  let subscribers = case dict.has_key(state.subscribers, edge) {
    True -> state.subscribers
    False -> dict.insert(state.subscribers, edge, process.monitor(edge))
  }
  send_snapshot(
    edge,
    stored_certificates(state) |> result.unwrap([]),
    challenges(state),
  )
  State(..state, subscribers:)
}

fn stored_certificates(
  state: State,
) -> Result(List(#(String, String, BitArray)), Nil) {
  case domains.list_all(state.db) {
    Error(_) -> Error(Nil)
    Ok(rows) ->
      Ok(
        list.filter_map(rows, fn(row) {
          case row.cert_chain_pem, row.cert_key_sealed {
            Some(chain), Some(key_sealed) ->
              sealed.unseal(
                state.deps.seal_key,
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

fn challenges(state: State) -> List(#(String, String)) {
  case acme_store.live_challenges(state.db) {
    Ok(live) -> list.map(live, fn(c) { #(c.token, c.key_authorization) })
    Error(_) -> []
  }
}

fn route(
  db: pog.Connection,
  upstream: Upstream,
  host: String,
) -> Result(#(String, Int), String) {
  case domains.find_route(db, string.lowercase(host)) {
    Ok(found) -> Ok(upstream(found))
    Error(_) -> Error("no running instance serves " <> host)
  }
}

fn challenge(db: pog.Connection, token: String) -> Result(String, Nil) {
  acme_store.get_challenge(db, token)
  |> result.map(fn(c) { c.key_authorization })
  |> result.replace_error(Nil)
}

/// An instance's address on its node: the guest side of the VM's tap
/// device. Must match node-agent's `network::tap_addresses` - node-agent
/// is started with the registry's node id (`NODE_AGENT_NODE_ID`) and
/// names each VM after its instance id.
pub fn guest_upstream(route: Route) -> #(String, Int) {
  #(
    guest_ip(uuid.to_string(route.node_id), uuid.to_string(route.instance_id)),
    route.target_port,
  )
}

pub fn guest_ip(node_id: String, vm_id: String) -> String {
  let node_slot = 1 + byte_sum(node_id) % 255
  let vm_slot = byte_sum(vm_id) % 64
  "172.16." <> int.to_string(node_slot) <> "." <> int.to_string(vm_slot * 4 + 2)
}

fn byte_sum(text: String) -> Int {
  bit_array.from_string(text) |> sum_bytes(0)
}

fn sum_bytes(bits: BitArray, acc: Int) -> Int {
  case bits {
    <<byte, rest:bytes>> -> sum_bytes(rest, acc + byte)
    _ -> acc
  }
}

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

@external(erlang, "control_plane_edge_gateway_ffi", "reply_route")
fn reply_route(
  reply: Pid,
  ref: Dynamic,
  result: Result(#(String, Int), String),
) -> Nil

@external(erlang, "control_plane_edge_gateway_ffi", "reply_challenge")
fn reply_challenge(reply: Pid, ref: Dynamic, result: Result(String, Nil)) -> Nil
