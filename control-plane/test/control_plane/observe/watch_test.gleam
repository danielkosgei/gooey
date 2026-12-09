import control_plane/deploy/node_agent_client
import control_plane/observe/collector.{Target}
import control_plane/observe/fixtures.{snap}
import control_plane/observe/snapshot
import control_plane/observe/watch
import gleam/erlang/process.{type Pid, type Subject}
import gleam/list
import gleam/option.{None, Some}
import gleam/string

/// Frames as they are delivered, with who they were for; and each sample
/// request, by VM.
type Probe {
  Probe(frames: Subject(#(Pid, String)), samples: Subject(String))
}

fn deps(probe: Probe, resolvable: List(String)) -> watch.Deps {
  watch.Deps(
    resolve: fn(vm_id) {
      case list.contains(resolvable, vm_id) {
        True ->
          Ok(Target(vm_id:, client: node_agent_client.client("127.0.0.1", 1)))
        False -> Error(Nil)
      }
    },
    sample: fn(target) {
      process.send(probe.samples, target.vm_id)
      case target.vm_id {
        "vm-crashing-sampler" -> panic as "the sampler fell over"
        "vm-failing" -> Error("the VM's observe agent could not be reached")
        _ -> Ok(snap(7, 1_700_000_000_000))
      }
    },
    stored: fn(vm_id) {
      case vm_id {
        "vm-stored" -> Some("{\"seq\":3}")
        _ -> None
      }
    },
    interval_ms: 50,
    duty_percent: 5,
    deliver: fn(pid, frame) { process.send(probe.frames, #(pid, frame)) },
  )
}

fn start(probe: Probe, resolvable: List(String)) -> Subject(watch.Message) {
  let assert Ok(started) =
    watch.start(process.new_name("watch_test"), deps(probe, resolvable))
  started.data
}

fn new_probe() -> Probe {
  Probe(frames: process.new_subject(), samples: process.new_subject())
}

/// A stand-in for a WebSocket connection: a process that only waits.
fn subscriber() -> Pid {
  process.spawn_unlinked(fn() { process.sleep_forever() })
}

fn next_frame(probe: Probe) -> #(Pid, String) {
  let assert Ok(frame) = process.receive(probe.frames, 2000)
  frame
}

fn drain(subject: Subject(a)) -> List(a) {
  case process.receive(subject, 0) {
    Ok(item) -> [item, ..drain(subject)]
    Error(Nil) -> []
  }
}

pub fn a_subscriber_gets_the_stored_snapshot_then_live_ones_test() {
  let probe = new_probe()
  let w = start(probe, ["vm-stored"])
  let sub = subscriber()
  watch.subscribe(w, "vm-stored", sub)

  let #(to, first) = next_frame(probe)
  assert to == sub
  assert first
    == "{\"type\":\"snapshot\",\"source\":\"stored\",\"vm_id\":\"vm-stored\",\"interval_ms\":null,\"snapshot\":{\"seq\":3}}"

  let #(to, live) = next_frame(probe)
  assert to == sub
  assert string.starts_with(
    live,
    "{\"type\":\"snapshot\",\"source\":\"live\",\"vm_id\":\"vm-stored\",\"interval_ms\":50,\"snapshot\":{\"seq\":7,",
  )
  // And again, an interval later.
  let #(_, again) = next_frame(probe)
  assert string.contains(again, "\"source\":\"live\"")
  process.kill(sub)
}

pub fn sampling_stops_when_the_last_subscriber_leaves_test() {
  let probe = new_probe()
  let w = start(probe, ["vm-a"])
  let one = subscriber()
  let two = subscriber()
  watch.subscribe(w, "vm-a", one)
  watch.subscribe(w, "vm-a", two)
  assert watch.watched(w) == [#("vm-a", 2)]

  // Both are sent every frame, from one sampler: about one request per
  // interval, not one per subscriber.
  process.sleep(500)
  let frames = drain(probe.frames)
  let to_one = list.count(frames, fn(f) { f.0 == one })
  let to_two = list.count(frames, fn(f) { f.0 == two })
  assert to_one >= 3
  assert to_one == to_two || to_one == to_two + 1
  let requests = list.length(drain(probe.samples))
  assert requests <= 11

  watch.unsubscribe(w, "vm-a", one)
  assert watch.watched(w) == [#("vm-a", 1)]
  // A subscriber that exits is forgotten too, and then nobody is watching.
  process.kill(two)
  process.sleep(50)
  assert watch.watched(w) == []
  let _ = drain(probe.samples)
  process.sleep(200)
  assert drain(probe.samples) == []
}

pub fn a_late_subscriber_is_sent_the_newest_live_frame_at_once_test() {
  let probe = new_probe()
  let w = start(probe, ["vm-b"])
  let first = subscriber()
  watch.subscribe(w, "vm-b", first)
  let #(_, live) = next_frame(probe)
  let late = subscriber()
  watch.subscribe(w, "vm-b", late)
  let frames = drain_until(probe, late)
  assert frames == live || string.contains(frames, "\"source\":\"live\"")
  process.kill(first)
  process.kill(late)
}

fn drain_until(probe: Probe, pid: Pid) -> String {
  let #(to, frame) = next_frame(probe)
  case to == pid {
    True -> frame
    False -> drain_until(probe, pid)
  }
}

pub fn a_vm_that_cannot_be_reached_is_reported_and_retried_test() {
  let probe = new_probe()
  let w = start(probe, ["vm-failing"])
  let sub = subscriber()
  watch.subscribe(w, "vm-nowhere", sub)
  watch.subscribe(w, "vm-failing", sub)
  let frames = [next_frame(probe).1, next_frame(probe).1, next_frame(probe).1]
  assert list.contains(
    frames,
    "{\"type\":\"error\",\"vm_id\":\"vm-nowhere\",\"error\":\"this VM is not running on a reachable node\"}",
  )
  assert list.contains(
    frames,
    "{\"type\":\"error\",\"vm_id\":\"vm-failing\",\"error\":\"the VM's observe agent could not be reached\"}",
  )
  // Still being tried.
  let _ = drain(probe.samples)
  process.sleep(300)
  assert list.length(drain(probe.samples)) >= 2
  process.kill(sub)
}

pub fn a_sampler_that_crashes_is_a_failed_sample_test() {
  let probe = new_probe()
  let w = start(probe, ["vm-crashing-sampler"])
  let sub = subscriber()
  watch.subscribe(w, "vm-crashing-sampler", sub)
  let #(_, frame) = next_frame(probe)
  assert frame
    == "{\"type\":\"error\",\"vm_id\":\"vm-crashing-sampler\",\"error\":\"taking the sample failed\"}"
  // The watch goes on.
  let #(_, again) = next_frame(probe)
  assert string.contains(again, "taking the sample failed")
  assert watch.watched(w) == [#("vm-crashing-sampler", 1)]
  process.kill(sub)
}

pub fn a_node_with_a_slow_scan_is_sampled_less_often_test() {
  let deps = deps(new_probe(), [])
  let slow =
    snapshot.Snapshot(
      ..snap(1, 0),
      cost: snapshot.Cost(scan_us: 320_000, reductions: 0),
    )
  let quick =
    snapshot.Snapshot(
      ..snap(1, 0),
      cost: snapshot.Cost(scan_us: 900, reductions: 0),
    )
  // 320 ms at 5% of a core: 6.4 s apart.
  assert watch.interval_for(deps, slow) == 6400
  assert watch.interval_for(deps, quick) == 50
}
