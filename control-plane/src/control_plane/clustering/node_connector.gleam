//// One actor per registered data-plane node, owning that node's
//// distributed-Erlang connection lifecycle: disconnected -> connecting ->
//// connected -> backoff -> connecting -> ...
////
//// See ../../../docs/clustering.md for the design this implements and
//// the tradeoffs it deliberately makes (per-node cookies, hidden
//// connections, no TLS yet, every connector independently subscribing
//// to node up/down events).

import control_plane/persistence/nodes.{type Node as PersistedNode}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/time/timestamp.{type Timestamp}

pub type ConnectionState {
  Disconnected
  /// Vestigial: the connect attempt is synchronous, so this state is
  /// never actually observable from outside the actor (a `GetStatus`
  /// call queues up behind the in-flight `Connect` message and only gets
  /// answered once the state has already moved to `Connected` or
  /// `Backoff`). Kept in the type in case connecting ever becomes
  /// asynchronous.
  Connecting
  Connected
  Backoff
}

pub type Status {
  Status(
    erlang_node_name: String,
    state: ConnectionState,
    attempt: Int,
    last_error: Option(String),
    last_transition_at: Timestamp,
  )
}

pub type Message {
  Connect
  NodeUp(Atom)
  NodeDown(Atom)
  GetStatus(reply_to: Subject(Status))
  Shutdown
}

pub type BackoffConfig {
  BackoffConfig(min_ms: Int, max_ms: Int)
}

pub const default_backoff = BackoffConfig(min_ms: 1000, max_ms: 60_000)

/// A connect attempt against `target`. Real production code should pass
/// `real_connect`; tests inject a fake instead, since this sandbox's
/// networking can't complete a real two-node distributed-Erlang handshake
/// (see the test file for what that means for coverage here).
pub type ConnectFn =
  fn(Atom) -> Result(Nil, String)

/// Wraps `net_kernel:hidden_connect_node/1` - a *hidden* connection, not
/// the plain `connect_node/1`. Distributed-Erlang connections are
/// transitively visible by default: connecting to node A and node B
/// would let A and B see each other through us, forming an unintended
/// mesh across data-plane nodes that should stay isolated from each
/// other. A hidden connection avoids that (see docs/clustering.md).
pub fn real_connect(target: Atom) -> Result(Nil, String) {
  case atom.to_string(hidden_connect_node(target)) {
    "true" -> Ok(Nil)
    "false" -> Error("failed to connect (unreachable, or cookie mismatch)")
    "ignored" -> Error("local node is not running in distributed mode")
    other -> Error("unexpected hidden_connect_node result: " <> other)
  }
}

type State {
  State(
    self: Subject(Message),
    target: Atom,
    cookie: Atom,
    backoff: BackoffConfig,
    connect: ConnectFn,
    conn_state: ConnectionState,
    attempt: Int,
    last_error: Option(String),
    last_transition_at: Timestamp,
  )
}

/// Start a connector for one node. Not supervised on its own - see
/// `control_plane/clustering.gleam`, which starts these under a
/// `factory_supervisor`.
pub fn start(
  node: PersistedNode,
  backoff: BackoffConfig,
  connect: ConnectFn,
) -> actor.StartResult(Subject(Message)) {
  actor.new_with_initialiser(1000, fn(self) {
    let target = atom.create(node.erlang_node_name)
    let cookie = atom.create(node.dist_cookie)

    // Process-wide, not scoped to `target`: every connector receives every
    // node's up/down events and filters by target itself (see the module
    // doc comment). Fine at the node counts this control plane deals
    // with; would be worth a shared dispatcher if that changes.
    let _ = monitor_nodes(True)

    let selector =
      process.new_selector()
      |> process.select(self)
      |> process.select_record(
        atom.create("nodeup"),
        fields: 1,
        mapping: decode_nodeup,
      )
      |> process.select_record(
        atom.create("nodedown"),
        fields: 2,
        mapping: decode_nodedown,
      )

    process.send(self, Connect)

    Ok(
      actor.initialised(State(
        self:,
        target:,
        cookie:,
        backoff:,
        connect:,
        conn_state: Disconnected,
        attempt: 0,
        last_error: None,
        last_transition_at: timestamp.system_time(),
      ))
      |> actor.selecting(selector)
      |> actor.returning(self),
    )
  })
  |> actor.on_message(handle_message)
  |> actor.start
}

pub fn get_status(subject: Subject(Message), timeout_ms: Int) -> Status {
  actor.call(subject, waiting: timeout_ms, sending: GetStatus)
}

fn handle_message(
  state: State,
  message: Message,
) -> actor.Next(State, Message) {
  case message {
    Connect -> handle_connect(state)
    NodeUp(node_atom) ->
      case node_atom == state.target {
        True -> actor.continue(transition(state, Connected, None, 0))
        False -> actor.continue(state)
      }
    NodeDown(node_atom) ->
      case node_atom == state.target, state.conn_state {
        True, Connected -> actor.continue(schedule_reconnect(state, "nodedown"))
        _, _ -> actor.continue(state)
      }
    GetStatus(reply_to) -> {
      process.send(reply_to, to_status(state))
      actor.continue(state)
    }
    Shutdown -> actor.stop()
  }
}

fn handle_connect(state: State) -> actor.Next(State, Message) {
  let _ = set_cookie(state.target, state.cookie)
  case state.connect(state.target) {
    Ok(_) -> actor.continue(transition(state, Connected, None, 0))
    Error(reason) -> actor.continue(schedule_reconnect(state, reason))
  }
}

/// Bump the attempt counter, schedule the next `Connect` after a jittered
/// backoff, and move to `Backoff`.
fn schedule_reconnect(state: State, reason: String) -> State {
  let next_attempt = state.attempt + 1
  let delay =
    backoff_delay_ms(next_attempt, state.backoff.min_ms, state.backoff.max_ms)
  process.send_after(state.self, delay, Connect)
  transition(state, Backoff, Some(reason), next_attempt)
}

fn transition(
  state: State,
  conn_state: ConnectionState,
  last_error: Option(String),
  attempt: Int,
) -> State {
  State(
    ..state,
    conn_state:,
    last_error:,
    attempt:,
    last_transition_at: timestamp.system_time(),
  )
}

fn to_status(state: State) -> Status {
  Status(
    erlang_node_name: atom.to_string(state.target),
    state: state.conn_state,
    attempt: state.attempt,
    last_error: state.last_error,
    last_transition_at: state.last_transition_at,
  )
}

fn decode_nodeup(message: Dynamic) -> Message {
  let decoder = {
    use node_atom <- decode.field(1, atom.decoder())
    decode.success(node_atom)
  }
  let assert Ok(node_atom) = decode.run(message, decoder)
    as "malformed {nodeup, Node} message from net_kernel"
  NodeUp(node_atom)
}

fn decode_nodedown(message: Dynamic) -> Message {
  let decoder = {
    use node_atom <- decode.field(1, atom.decoder())
    decode.success(node_atom)
  }
  let assert Ok(node_atom) = decode.run(message, decoder)
    as "malformed {nodedown, Node, Info} message from net_kernel"
  NodeDown(node_atom)
}

/// The pre-jitter backoff ceiling: exponential from `min_ms`, capped at
/// `max_ms`. Pulled out from `backoff_delay_ms` so it can be tested
/// deterministically - the jitter on top of it can't be.
pub fn backoff_cap_ms(attempt: Int, min_ms: Int, max_ms: Int) -> Int {
  case attempt <= 0 {
    True -> 0
    False -> {
      // Capping the exponent, not just the result, keeps `pow2` cheap and
      // avoids ever computing a huge intermediate value during long
      // flapping periods where `attempt` keeps climbing.
      let capped_attempt = int.min(attempt, 32)
      int.min(min_ms * pow2(capped_attempt - 1), max_ms)
    }
  }
}

/// Full jitter: a uniformly random delay between 0 and the backoff cap.
/// Avoids the thundering-herd reconnect storm a fixed or non-jittered
/// exponential backoff would cause when many nodes recover from a
/// partition at once.
pub fn backoff_delay_ms(attempt: Int, min_ms: Int, max_ms: Int) -> Int {
  case backoff_cap_ms(attempt, min_ms, max_ms) {
    0 -> 0
    cap -> random_int(cap)
  }
}

fn pow2(n: Int) -> Int {
  case n <= 0 {
    True -> 1
    False -> 2 * pow2(n - 1)
  }
}

@external(erlang, "net_kernel", "hidden_connect_node")
fn hidden_connect_node(target: Atom) -> Atom

@external(erlang, "net_kernel", "monitor_nodes")
fn monitor_nodes(flag: Bool) -> Bool

@external(erlang, "erlang", "set_cookie")
fn set_cookie(node: Atom, cookie: Atom) -> Bool

@external(erlang, "rand", "uniform")
fn random_int(n: Int) -> Int
