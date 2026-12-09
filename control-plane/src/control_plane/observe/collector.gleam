//// Pulls runtime-health snapshots from every running instance's node and
//// keeps them: in the database, the durable record (`observe/store`), and in
//// memory, the cursor each VM is fetched from and the last few snapshots
//// (`observe/sink`).
////
//// Why a pull, on a timer: the guest observe agent samples on its own clock
//// into a small bounded buffer (docs/node-observability.md), and the control
//// plane can only reach a guest through the node-agent on its host. So
//// "streaming" is a cursor: each poll asks each VM for snapshots after the
//// last `seq` held, once. A control plane that is down or slow costs the
//// node nothing but a full buffer, and the gap that causes is counted
//// (`sink.Info.lost`), not hidden.
////
//// Storage: what a poll accepts is written once the poll has finished, in one
//// statement. A write that fails is kept and tried again with the next one,
//// up to `max_unstored` snapshots; past that the oldest are given up, and
//// the log says so. Retention (`store.prune`) runs on a timer of its own.
////
//// The fetching happens in a process of its own, so a node that is slow to
//// answer never delays a query of the data already held; polls do not
//// overlap (a tick during a poll is skipped).

import control_plane/deploy/node_agent_client.{type Client, type ClientError}
import control_plane/observe/sink.{type Sink}
import control_plane/observe/snapshot.{type Batch, type Snapshot}
import control_plane/observe/store
import control_plane/persistence/ids
import control_plane/persistence/instances
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/io
import gleam/list
import gleam/otp/actor
import gleam/otp/supervision
import gleam/string
import pog

/// A VM to sample and the node-agent that can reach it.
pub type Target {
  Target(vm_id: String, client: Client)
}

pub type Message {
  Tick
  /// Poll every target now, and reply when done (for tests).
  PollNow(reply_to: Subject(Nil))
  /// One target's answer, from the polling process.
  Fetched(vm_id: String, result: Result(Batch, String))
  PollFinished
  Prune
  Latest(vm_id: String, reply_to: Subject(Result(Snapshot, Nil)))
  History(vm_id: String, reply_to: Subject(List(Snapshot)))
  Info(vm_id: String, reply_to: Subject(Result(sink.Info, Nil)))
  VmIds(reply_to: Subject(List(String)))
}

pub type Deps {
  Deps(
    /// Who to sample now.
    targets: fn() -> List(Target),
    /// One request: snapshots after `since`, given the boot last seen.
    fetch: fn(Target, Int, Int, Int) -> Result(Batch, ClientError),
    interval_ms: Int,
    /// Snapshots kept per VM in memory, and VMs kept.
    per_vm_capacity: Int,
    max_vms: Int,
    /// Snapshots asked for per request, and requests per VM per poll.
    batch_size: Int,
    max_rounds: Int,
    /// Writes snapshots to the store, each with its VM's id. An error leaves
    /// them to be written again with the next poll.
    persist: fn(List(#(String, Snapshot))) -> Result(Nil, String),
    /// Deletes what is past retention, every `prune_interval_ms`.
    prune: fn() -> Nil,
    prune_interval_ms: Int,
  )
}

type State {
  State(
    self: Subject(Message),
    deps: Deps,
    sink: Sink,
    polling: Bool,
    /// Accepted since the last write, newest first.
    to_store: List(#(String, Snapshot)),
    /// Not yet written because an earlier write failed, oldest first.
    unstored: List(#(String, Snapshot)),
  )
}

/// Ten minutes of history per VM in memory at the guest's default 5 s
/// interval, for up to 1000 VMs. The store keeps the full history; this is
/// the collector's own recent window.
pub const default_per_vm_capacity = 120

pub const default_max_vms = 1000

/// Snapshots held back while the store is unavailable: about 20 minutes of
/// samples from 50 VMs at the default interval.
pub const max_unstored = 20_000

/// How often retention runs: hourly.
pub const default_prune_interval_ms = 3_600_000

pub fn start(deps: Deps) -> actor.StartResult(Subject(Message)) {
  actor.new_with_initialiser(5000, fn(self) {
    process.send_after(self, deps.interval_ms, Tick)
    process.send_after(self, deps.prune_interval_ms, Prune)
    let sink =
      sink.new(per_vm_capacity: deps.per_vm_capacity, max_vms: deps.max_vms)
    actor.initialised(
      State(self:, deps:, sink:, polling: False, to_store: [], unstored: []),
    )
    |> actor.returning(self)
    |> Ok
  })
  |> actor.on_message(handle)
  |> actor.start
}

/// Supervised, sampling every running instance through its node's agent,
/// and keeping what it takes in the database. `client_for` maps a node's
/// mesh address to the node-agent client.
pub fn supervised(
  db: pog.Connection,
  client_for: fn(String) -> Client,
) -> supervision.ChildSpecification(Subject(Message)) {
  supervision.worker(fn() {
    start(Deps(
      targets: fn() { db_targets(db, client_for) },
      fetch: fetch_over_http,
      interval_ms: 5000,
      per_vm_capacity: default_per_vm_capacity,
      max_vms: default_max_vms,
      batch_size: 5,
      max_rounds: 3,
      persist: fn(items) {
        case store.write(db, items) {
          Ok(Nil) -> Ok(Nil)
          Error(err) -> Error(string.inspect(err))
        }
      },
      prune: fn() { prune_store(db) },
      prune_interval_ms: default_prune_interval_ms,
    ))
  })
}

fn prune_store(db: pog.Connection) -> Nil {
  let now = store.now_ms()
  case
    store.prune(
      db,
      now - store.samples_retention_ms,
      now - store.snapshots_retention_ms,
    )
  {
    Ok(Nil) -> Nil
    Error(err) ->
      io.println_error("observe: retention failed: " <> string.inspect(err))
  }
}

/// The running instances. A database that cannot be read gives none - the
/// next poll tries again.
pub fn db_targets(
  db: pog.Connection,
  client_for: fn(String) -> Client,
) -> List(Target) {
  case instances.list_observable(db) {
    Ok(rows) ->
      list.map(rows, fn(row) {
        Target(
          vm_id: ids.instance_id_to_string(row.instance_id),
          client: client_for(row.mesh_ip),
        )
      })
    Error(_) -> []
  }
}

fn fetch_over_http(
  target: Target,
  since: Int,
  max: Int,
  boot: Int,
) -> Result(Batch, ClientError) {
  node_agent_client.observe(target.client, target.vm_id, since:, max:, boot:)
}

pub fn poll_now(collector: Subject(Message)) -> Nil {
  actor.call(collector, waiting: 60_000, sending: PollNow)
}

pub fn latest(
  collector: Subject(Message),
  vm_id: String,
) -> Result(Snapshot, Nil) {
  actor.call(collector, waiting: 5000, sending: Latest(vm_id, _))
}

/// Oldest first.
pub fn history(collector: Subject(Message), vm_id: String) -> List(Snapshot) {
  actor.call(collector, waiting: 5000, sending: History(vm_id, _))
}

pub fn info(
  collector: Subject(Message),
  vm_id: String,
) -> Result(sink.Info, Nil) {
  actor.call(collector, waiting: 5000, sending: Info(vm_id, _))
}

pub fn vm_ids(collector: Subject(Message)) -> List(String) {
  actor.call(collector, waiting: 5000, sending: VmIds)
}

fn handle(state: State, message: Message) -> actor.Next(State, Message) {
  case message {
    Tick -> {
      process.send_after(state.self, state.deps.interval_ms, Tick)
      case state.polling {
        // The last poll is still going (a node is slow): don't pile up.
        True -> actor.continue(state)
        False -> actor.continue(start_poll(state))
      }
    }
    PollNow(reply_to) -> {
      let targets = state.deps.targets()
      let sink = sink.retain(state.sink, vm_ids_of(targets))
      let #(sink, to_store) =
        list.fold(targets, #(sink, state.to_store), fn(acc, target) {
          let #(sink, to_store) = acc
          let result = poll_target(state.deps, sink, target)
          absorb(sink, to_store, target.vm_id, result)
        })
      let state = flush(State(..state, sink:, to_store:))
      process.send(reply_to, Nil)
      actor.continue(state)
    }
    Fetched(vm_id, result) -> {
      let #(sink, to_store) = absorb(state.sink, state.to_store, vm_id, result)
      actor.continue(State(..state, sink:, to_store:))
    }
    PollFinished -> actor.continue(flush(State(..state, polling: False)))
    Prune -> {
      process.send_after(state.self, state.deps.prune_interval_ms, Prune)
      state.deps.prune()
      actor.continue(state)
    }
    Latest(vm_id, reply_to) -> {
      process.send(reply_to, sink.latest(state.sink, vm_id))
      actor.continue(state)
    }
    History(vm_id, reply_to) -> {
      process.send(reply_to, sink.history(state.sink, vm_id))
      actor.continue(state)
    }
    Info(vm_id, reply_to) -> {
      process.send(reply_to, sink.info(state.sink, vm_id))
      actor.continue(state)
    }
    VmIds(reply_to) -> {
      process.send(reply_to, sink.vm_ids(state.sink))
      actor.continue(state)
    }
  }
}

fn vm_ids_of(targets: List(Target)) -> List(String) {
  list.map(targets, fn(target) { target.vm_id })
}

/// Takes one target's result into the sink, and queues the snapshots it
/// added for the store. A failed fetch is recorded against the VM and queues
/// nothing.
fn absorb(
  sink: Sink,
  to_store: List(#(String, Snapshot)),
  vm_id: String,
  result: Result(Batch, String),
) -> #(Sink, List(#(String, Snapshot))) {
  case result {
    Ok(batch) -> {
      let #(sink, added) = sink.ingest_new(sink, batch)
      let to_store =
        list.fold(added, to_store, fn(acc, snap) { [#(vm_id, snap), ..acc] })
      #(sink, to_store)
    }
    Error(reason) -> #(sink.record_error(sink, vm_id, reason), to_store)
  }
}

/// Writes what has been queued, along with anything an earlier write failed
/// to take. On failure the snapshots are kept for the next flush, the oldest
/// given up if there are more than `max_unstored`.
fn flush(state: State) -> State {
  let pending = list.append(state.unstored, list.reverse(state.to_store))
  case pending {
    [] -> State(..state, to_store: [])
    _ ->
      case state.deps.persist(pending) {
        Ok(Nil) -> State(..state, to_store: [], unstored: [])
        Error(reason) -> {
          let overflow = list.length(pending) - max_unstored
          let kept = case overflow > 0 {
            True -> list.drop(pending, overflow)
            False -> pending
          }
          io.println_error(
            "observe: could not store "
            <> int.to_string(list.length(pending))
            <> " snapshots, keeping "
            <> int.to_string(list.length(kept))
            <> " to try again: "
            <> reason,
          )
          State(..state, to_store: [], unstored: kept)
        }
      }
  }
}

/// Starts a poll in a process of its own, which reports each target's result
/// back as it arrives. Its starting cursors are read here, from the sink, so
/// the process needs no access to it.
fn start_poll(state: State) -> State {
  let targets = state.deps.targets()
  let sink = sink.retain(state.sink, vm_ids_of(targets))
  let self = state.self
  let deps = state.deps
  let _ =
    process.spawn(fn() {
      list.each(targets, fn(target) {
        process.send(
          self,
          Fetched(target.vm_id, poll_target(deps, sink, target)),
        )
      })
      process.send(self, PollFinished)
    })
  State(..state, sink:, polling: True)
}

/// Fetches what one VM has beyond the cursor, up to `max_rounds` requests
/// of `batch_size` while it keeps returning full batches - so a reader that
/// fell behind catches up without a request storm. The result is one merged
/// batch (the node's bookkeeping from the last request).
fn poll_target(
  deps: Deps,
  sink: Sink,
  target: Target,
) -> Result(Batch, String) {
  let #(since, boot) = case sink.info(sink, target.vm_id) {
    Ok(info) -> #(info.cursor, info.boot_ms)
    Error(Nil) -> #(0, 0)
  }
  fetch_rounds(deps, target, since, boot, deps.max_rounds, [])
}

fn fetch_rounds(
  deps: Deps,
  target: Target,
  since: Int,
  boot: Int,
  rounds_left: Int,
  collected: List(Snapshot),
) -> Result(Batch, String) {
  case deps.fetch(target, since, deps.batch_size, boot) {
    Error(err) -> Error(describe(err))
    Ok(batch) -> {
      let collected = list.append(collected, batch.snapshots)
      let merged = snapshot.Batch(..batch, snapshots: collected)
      let newest = case list.last(batch.snapshots) {
        Ok(snap) -> snap.seq
        Error(Nil) -> since
      }
      // A full batch with more behind it: ask again from where it ended,
      // under the boot it reported (which the next request must now match).
      case
        list.length(batch.snapshots) >= deps.batch_size
        && newest < batch.latest
        && rounds_left > 1
      {
        True ->
          case
            fetch_rounds(
              deps,
              target,
              newest,
              batch.boot_ms,
              rounds_left - 1,
              collected,
            )
          {
            Ok(later) -> Ok(later)
            // The first part is still worth keeping.
            Error(_) -> Ok(merged)
          }
        False -> Ok(merged)
      }
    }
  }
}

fn describe(err: ClientError) -> String {
  case err {
    node_agent_client.RequestFailed(reason) ->
      "node-agent unreachable: " <> reason
    node_agent_client.NotFound -> "node-agent has no such running VM"
    node_agent_client.AlreadyExists -> "unexpected: already exists"
    node_agent_client.UnexpectedResponse(status, body) ->
      "node-agent answered " <> string.inspect(status) <> ": " <> body
    node_agent_client.DecodeFailed(reason) ->
      "could not read node-agent's reply: " <> reason
  }
}
