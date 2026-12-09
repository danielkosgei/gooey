//// Live snapshots for VMs someone is watching: what the web UI's
//// supervision-tree view subscribes to (docs/observe-storage.md, "Watching").
////
//// The collector reads every VM every 5 s, from what each node sampled on its
//// own 5 s clock, so a change on a node can take ~12 s to reach a reader.
//// That is fine for history and too slow for watching a tree crash and
//// restart. So while at least one subscriber watches a VM, this asks the VM's
//// node-agent for a snapshot taken now (`observe/sample`) about once a second,
//// and pushes each one to every subscriber of that VM. Nobody watching, no
//// requests.
////
//// A sample taken on request is a full scan on the node, which the node's own
//// duty-cycle governor does not limit, so the same budget is kept from here:
//// the next request waits at least `scan_us * 100 / duty_percent` (a node
//// whose scan takes 50 ms is asked every second, one whose scan takes 320 ms
//// every 6.4 s). Each frame says the interval in force.
////
//// Subscribers are processes (the WebSocket connections in
//// `control_plane_observe_http`); each gets frames as `{observe_watch_frame,
//// Text}` messages, JSON text:
////
//// * `{"type": "snapshot", "source": "live" | "stored", "vm_id",
////   "interval_ms", "snapshot": {...}}` - `stored` is the newest snapshot in
////   the database, sent at once on subscribing so the view is not empty while
////   the first live sample is taken (`interval_ms` is null for it).
//// * `{"type": "error", "vm_id", "error"}` - the VM is not running, or its
////   node could not be reached; sampling goes on, so a VM that starts or a
////   node that comes back is picked up.
////
//// A subscriber that exits is forgotten (it is monitored).

import control_plane/deploy/node_agent_client
import control_plane/observe/collector.{type Target}
import control_plane/observe/snapshot.{type Snapshot}
import control_plane/observe/snapshot_encode
import control_plane/observe/store
import gleam/dict.{type Dict}
import gleam/erlang/process.{type Monitor, type Pid, type Subject}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/otp/supervision
import gleam/result
import gleam/string
import pog

pub type Deps {
  Deps(
    /// The VM's node-agent, if the VM is running on a reachable node.
    resolve: fn(String) -> Result(Target, Nil),
    /// A snapshot of the VM taken now.
    sample: fn(Target) -> Result(Snapshot, String),
    /// The newest stored snapshot body of the VM (JSON text), if any.
    stored: fn(String) -> Option(String),
    /// The fastest a watched VM is sampled.
    interval_ms: Int,
    /// The share of one core a watched node's scans may use, in percent.
    duty_percent: Int,
    /// Delivers a frame to a subscriber.
    deliver: fn(Pid, String) -> Nil,
  )
}

pub const default_interval_ms = 1000

/// The guest's own budget for scanning (`max_duty_percent`).
pub const default_duty_percent = 5

pub opaque type Message {
  Subscribe(vm_id: String, subscriber: Pid)
  Unsubscribe(vm_id: String, subscriber: Pid)
  /// A monitored process went: a subscriber, or a sampler.
  Down(pid: Pid)
  Ignore
  Tick(vm_id: String, generation: Int)
  Sampled(
    vm_id: String,
    generation: Int,
    result: Result(Snapshot, String),
    took_ms: Int,
  )
  Watched(reply_to: Subject(List(#(String, Int))))
}

type Watch {
  Watch(
    /// Tells this watch's ticks and samples from those of an earlier watch
    /// of the same VM that has since stopped.
    generation: Int,
    subscribers: List(Pid),
    target: Option(Target),
    in_flight: Bool,
    /// The process taking the sample in flight, monitored: one that dies
    /// without answering is a failed sample, not a watch stuck forever.
    sampler: Option(Pid),
    /// The newest frame, for a subscriber that joins between samples.
    last_frame: Option(String),
  )
}

type State {
  State(
    self: Subject(Message),
    deps: Deps,
    watches: Dict(String, Watch),
    /// Each subscriber's monitor and the VMs it watches.
    subscribers: Dict(Pid, #(Monitor, List(String))),
    next_generation: Int,
  )
}

/// Supervised and named, so the HTTP layer's connections reach the same
/// actor after a restart. VMs are found the way the collector finds them
/// (`collector.db_targets`); `client_for` maps a node's mesh address to its
/// node-agent client.
pub fn supervised(
  name: process.Name(Message),
  db: pog.Connection,
  client_for: fn(String) -> node_agent_client.Client,
) -> supervision.ChildSpecification(Subject(Message)) {
  supervision.worker(fn() { start(name, production_deps(db, client_for)) })
}

pub fn production_deps(
  db: pog.Connection,
  client_for: fn(String) -> node_agent_client.Client,
) -> Deps {
  Deps(
    resolve: fn(vm_id) {
      collector.db_targets(db, client_for)
      |> list.find(fn(target) { target.vm_id == vm_id })
    },
    sample: sample_over_http,
    stored: fn(vm_id) {
      case store.latest_body(db, vm_id) {
        Ok(body) -> body
        Error(_) -> None
      }
    },
    interval_ms: default_interval_ms,
    duty_percent: default_duty_percent,
    deliver: deliver_frame,
  )
}

pub fn start(
  name: process.Name(Message),
  deps: Deps,
) -> actor.StartResult(Subject(Message)) {
  actor.new_with_initialiser(5000, fn(self) {
    let selector =
      process.new_selector()
      |> process.select(self)
      |> process.select_monitors(fn(down) {
        case down {
          process.ProcessDown(pid:, ..) -> Down(pid)
          process.PortDown(..) -> Ignore
        }
      })
    State(
      self:,
      deps:,
      watches: dict.new(),
      subscribers: dict.new(),
      next_generation: 1,
    )
    |> actor.initialised
    |> actor.selecting(selector)
    |> actor.returning(self)
    |> Ok
  })
  |> actor.named(name)
  |> actor.on_message(handle)
  |> actor.start
}

/// Starts sending `subscriber` frames for `vm_id`.
pub fn subscribe(
  watch: Subject(Message),
  vm_id: String,
  subscriber: Pid,
) -> Nil {
  process.send(watch, Subscribe(vm_id, subscriber))
}

pub fn unsubscribe(
  watch: Subject(Message),
  vm_id: String,
  subscriber: Pid,
) -> Nil {
  process.send(watch, Unsubscribe(vm_id, subscriber))
}

/// The VMs being watched and how many subscribers each has (for tests).
pub fn watched(watch: Subject(Message)) -> List(#(String, Int)) {
  process.call(watch, 5000, Watched)
}

/// The subject of the actor registered under `name`.
pub fn named(name: process.Name(Message)) -> Subject(Message) {
  process.named_subject(name)
}

fn handle(state: State, message: Message) -> actor.Next(State, Message) {
  case message {
    Subscribe(vm_id, subscriber) ->
      actor.continue(add_subscriber(state, vm_id, subscriber))
    Unsubscribe(vm_id, subscriber) ->
      actor.continue(remove_subscriber(state, vm_id, subscriber))
    Down(pid) ->
      case dict.get(state.subscribers, pid) {
        Ok(#(_, vm_ids)) ->
          actor.continue(
            list.fold(vm_ids, state, fn(state, vm_id) {
              remove_subscriber(state, vm_id, pid)
            }),
          )
        Error(Nil) -> actor.continue(sampler_down(state, pid))
      }
    Ignore -> actor.continue(state)
    Tick(vm_id, generation) ->
      actor.continue(case current(state, vm_id, generation) {
        Ok(watch) -> tick(state, vm_id, watch)
        Error(Nil) -> state
      })
    Sampled(vm_id, generation, result, took_ms) ->
      actor.continue(case current(state, vm_id, generation) {
        Ok(watch) -> sampled(state, vm_id, watch, result, took_ms)
        Error(Nil) -> state
      })
    Watched(reply_to) -> {
      process.send(
        reply_to,
        dict.to_list(state.watches)
          |> list.map(fn(entry) {
            #(entry.0, list.length({ entry.1 }.subscribers))
          })
          |> list.sort(fn(a, b) { string.compare(a.0, b.0) }),
      )
      actor.continue(state)
    }
  }
}

fn current(state: State, vm_id: String, generation: Int) -> Result(Watch, Nil) {
  case dict.get(state.watches, vm_id) {
    Ok(watch) if watch.generation == generation -> Ok(watch)
    _ -> Error(Nil)
  }
}

fn add_subscriber(state: State, vm_id: String, subscriber: Pid) -> State {
  let state = remember_subscriber(state, vm_id, subscriber)
  case dict.get(state.watches, vm_id) {
    Ok(watch) -> {
      case list.contains(watch.subscribers, subscriber) {
        True -> Nil
        False -> greet(state.deps, vm_id, watch.last_frame, subscriber)
      }
      let watch =
        Watch(
          ..watch,
          subscribers: list.unique([subscriber, ..watch.subscribers]),
        )
      State(..state, watches: dict.insert(state.watches, vm_id, watch))
    }
    Error(Nil) -> {
      greet(state.deps, vm_id, None, subscriber)
      let generation = state.next_generation
      let watch =
        Watch(
          generation:,
          subscribers: [subscriber],
          target: None,
          in_flight: False,
          sampler: None,
          last_frame: None,
        )
      // The first live sample is taken now, not an interval from now.
      process.send(state.self, Tick(vm_id, generation))
      State(
        ..state,
        watches: dict.insert(state.watches, vm_id, watch),
        next_generation: generation + 1,
      )
    }
  }
}

/// What a new subscriber is sent at once: the newest live frame, or else the
/// newest stored snapshot.
fn greet(
  deps: Deps,
  vm_id: String,
  last_frame: Option(String),
  subscriber: Pid,
) -> Nil {
  case last_frame {
    Some(frame) -> deps.deliver(subscriber, frame)
    None ->
      case deps.stored(vm_id) {
        Some(body) ->
          deps.deliver(subscriber, snapshot_frame(vm_id, "stored", None, body))
        None -> Nil
      }
  }
}

fn remember_subscriber(state: State, vm_id: String, subscriber: Pid) -> State {
  let entry = case dict.get(state.subscribers, subscriber) {
    Ok(#(monitor, vm_ids)) -> #(monitor, list.unique([vm_id, ..vm_ids]))
    Error(Nil) -> #(process.monitor(subscriber), [vm_id])
  }
  State(..state, subscribers: dict.insert(state.subscribers, subscriber, entry))
}

fn remove_subscriber(state: State, vm_id: String, subscriber: Pid) -> State {
  let subscribers = case dict.get(state.subscribers, subscriber) {
    Ok(#(monitor, vm_ids)) ->
      case list.filter(vm_ids, fn(id) { id != vm_id }) {
        [] -> {
          process.demonitor_process(monitor)
          dict.delete(state.subscribers, subscriber)
        }
        rest -> dict.insert(state.subscribers, subscriber, #(monitor, rest))
      }
    Error(Nil) -> state.subscribers
  }
  let watches = case dict.get(state.watches, vm_id) {
    Ok(watch) ->
      case list.filter(watch.subscribers, fn(pid) { pid != subscriber }) {
        // The last one gone: stop. A tick or sample still on its way is
        // ignored, by generation.
        [] -> dict.delete(state.watches, vm_id)
        rest ->
          dict.insert(state.watches, vm_id, Watch(..watch, subscribers: rest))
      }
    Error(Nil) -> state.watches
  }
  State(..state, watches:, subscribers:)
}

fn tick(state: State, vm_id: String, watch: Watch) -> State {
  case watch.in_flight {
    True -> state
    False -> {
      let target = case watch.target {
        Some(target) -> Ok(target)
        None -> state.deps.resolve(vm_id)
      }
      case target {
        Error(Nil) -> {
          broadcast(
            state.deps,
            watch,
            error_frame(vm_id, "this VM is not running on a reachable node"),
          )
          process.send_after(
            state.self,
            state.deps.interval_ms,
            Tick(vm_id, watch.generation),
          )
          state
        }
        Ok(target) -> {
          let self = state.self
          let sample = state.deps.sample
          let generation = watch.generation
          let sampler =
            process.spawn_unlinked(fn() {
              let started = store.now_ms()
              let result = sample(target)
              process.send(
                self,
                Sampled(vm_id, generation, result, store.now_ms() - started),
              )
            })
          process.monitor(sampler)
          let watch =
            Watch(
              ..watch,
              target: Some(target),
              in_flight: True,
              sampler: Some(sampler),
            )
          State(..state, watches: dict.insert(state.watches, vm_id, watch))
        }
      }
    }
  }
}

fn sampled(
  state: State,
  vm_id: String,
  watch: Watch,
  result: Result(Snapshot, String),
  took_ms: Int,
) -> State {
  let #(watch, delay) = case result {
    Ok(snap) -> {
      let interval = interval_for(state.deps, snap)
      let frame =
        snapshot_frame(
          vm_id,
          "live",
          Some(interval),
          json.to_string(snapshot_encode.encode(snap)),
        )
      broadcast(state.deps, watch, frame)
      // The interval counts from when the request started.
      #(Watch(..watch, last_frame: Some(frame)), int.max(0, interval - took_ms))
    }
    Error(reason) -> {
      broadcast(state.deps, watch, error_frame(vm_id, reason))
      // Found again next time: the VM may have moved, or stopped.
      #(Watch(..watch, target: None), state.deps.interval_ms)
    }
  }
  process.send_after(state.self, delay, Tick(vm_id, watch.generation))
  let watch = Watch(..watch, in_flight: False, sampler: None)
  State(..state, watches: dict.insert(state.watches, vm_id, watch))
}

/// A sampler that exited. After answering, that is expected (the answer
/// arrives first, so the watch is no longer waiting on it); before, the
/// sample failed.
fn sampler_down(state: State, pid: Pid) -> State {
  let waiting =
    dict.to_list(state.watches)
    |> list.find(fn(entry) { { entry.1 }.sampler == Some(pid) })
  case waiting {
    Ok(#(vm_id, watch)) ->
      sampled(state, vm_id, watch, Error("taking the sample failed"), 0)
    Error(Nil) -> state
  }
}

/// How long until the next sample of a node whose last scan is in `snap`.
pub fn interval_for(deps: Deps, snap: Snapshot) -> Int {
  let floor =
    { snap.cost.scan_us * 100 + deps.duty_percent * 1000 - 1 }
    / { deps.duty_percent * 1000 }
  int.max(deps.interval_ms, floor)
}

fn broadcast(deps: Deps, watch: Watch, frame: String) -> Nil {
  list.each(watch.subscribers, fn(pid) { deps.deliver(pid, frame) })
}

fn snapshot_frame(
  vm_id: String,
  source: String,
  interval_ms: Option(Int),
  body: String,
) -> String {
  "{\"type\":\"snapshot\",\"source\":"
  <> json.to_string(json.string(source))
  <> ",\"vm_id\":"
  <> json.to_string(json.string(vm_id))
  <> ",\"interval_ms\":"
  <> json.to_string(json.nullable(interval_ms, json.int))
  <> ",\"snapshot\":"
  <> body
  <> "}"
}

fn error_frame(vm_id: String, reason: String) -> String {
  json.object([
    #("type", json.string("error")),
    #("vm_id", json.string(vm_id)),
    #("error", json.string(reason)),
  ])
  |> json.to_string
}

pub fn sample_over_http(target: Target) -> Result(Snapshot, String) {
  node_agent_client.observe_sample(target.client, target.vm_id)
  |> result.map_error(describe_client_error)
  |> result.try(fn(batch) {
    case list.last(batch.snapshots) {
      Ok(snap) -> Ok(snap)
      Error(Nil) -> Error("the node returned no snapshot")
    }
  })
}

fn describe_client_error(err: node_agent_client.ClientError) -> String {
  case err {
    node_agent_client.NotFound -> "this VM is not running on its node"
    node_agent_client.UnexpectedResponse(502, _) ->
      "the VM's observe agent could not be reached"
    _ -> "the VM's node could not be reached: " <> string.inspect(err)
  }
}

@external(erlang, "control_plane_observe_watch_ffi", "deliver")
fn deliver_frame(subscriber: Pid, frame: String) -> Nil
