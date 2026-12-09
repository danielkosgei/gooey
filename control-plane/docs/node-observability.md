# Runtime observability of tenant nodes

Status: **implemented and verified** against `recon` and the observer backend on a
real BEAM node (§7); **not yet run inside a real Firecracker microVM** (no `/dev/kvm`
here - §9).

The control plane can see, for every running instance, the health of the BEAM
node it runs on: its supervision tree, the busiest processes, memory, reduction
rates and mailbox lengths. This document is the design, the snapshot schema the
downstream tasks read, the overhead, and how the numbers were checked.

## 1. Where it lives, and why not where the task said

The task was to add a sampler "to the node agent" that uses `:recon` /
`:observer_cli`. The node agent is a Rust binary (`node-agent/docs/design.md`
§1a), not a BEAM node, so it has no processes, supervisors or mailboxes of its
own to sample. The BEAM nodes are the **tenant releases inside the VMs**. So:

```
  guest VM (tenant's BEAM)                 host                          control plane
  ┌──────────────────────────┐   tap link  ┌──────────────┐   HTTP     ┌────────────────────┐
  │ gooey_observe_agent      │◄───────────►│  node-agent  │◄──────────►│ observe/collector   │
  │  ticker ─► sampler proc  │  line proto │  observe.rs  │ GET        │  └─ observe/sink     │
  │            (gooey_observe)│ port 4500  │              │ /vms/:id/  │     (Postgres)       │
  │  bounded buffer, seq     │             │              │  observe   │                      │
  └──────────────────────────┘             └──────────────┘            └────────────────────┘
```

* **`priv/guest_agent/gooey_observe.erl`** - the collection: one function,
  `sample/2`. **`gooey_observe_agent.erl`** - the timer, the bounded buffer, the
  sequence numbers and the TCP side. Both are staged into every release and
  started by the patched `entrypoint.sh` right after the hot-upgrade agent
  (`hot_upgrade.stage_guest_agent`), exactly as that agent is.
* **`node-agent/src/observe.rs`** - relays: `GET /vms/:id/observe` (a cursor
  read of the buffer) and `GET /vms/:id/observe/sample` (a fresh snapshot).
  The control plane cannot reach a guest directly, and node-agent shares a
  host with every VM it starts - the same reason hot-upgrade goes through it.
* **`control-plane/src/control_plane/observe/`** - `snapshot` (the schema),
  `sink` (a bounded in-memory store with gap and restart detection),
  `collector` (a supervised actor that polls every running instance).

**It does not use `recon` or `observer_cli` at runtime.** They are hex
packages and the guest has OTP's standard libraries and nothing else (the
guest agent is staged as plain `erlc`-compiled files). What they and the
`observer` GUI read is `erlang:processes/0`, `process_info/2`,
`erlang:memory/0` and `supervisor:which_children/1`; the sampler reads the same.
`recon` and the observer backend are the **ground truth the sampler is checked
against** (§7), where they can be downloaded.

**Why a pull, and why the guest buffers.** The guest has no route to the control
plane, so there is nothing for it to "stream" to; the control plane (through
node-agent) asks. The guest samples on its own clock into a small bounded buffer
and the reader asks for "everything after `seq` N". That gives:

* a slow or absent reader costs the node nothing but a full buffer - no
  blocking send, no growing queue, nothing on the distribution channel (the
  guest does not join distributed Erlang for this at all; there is no
  heartbeat to disturb);
* a gap is **visible**: the buffer drops its oldest snapshot when full and
  counts it; the reader sees `seq` jump and the drop counters;
* a restart is **visible**: every snapshot carries the node's `boot_ms`.

## 2. Snapshot schema

`control_plane/observe/snapshot.gleam` is the typed form; this is the JSON the
guest produces (schema version 1). All `memory` values are **bytes**
(`process_info(memory)` and `erlang:memory/0` already are; heap and stack sizes
are in words and are not reported, so nothing here needs converting).

| Field | Meaning |
|---|---|
| `seq` | Per boot, from 1, +1 per stored snapshot. The reader's gap detector. |
| `boot_ms` | Unix ms when the node started. A different value = the node restarted and `seq` begins again. |
| `taken_at_ms`, `node`, `otp_release`, `uptime_ms` | When and where. |
| `memory` | `erlang:memory/0` as a map: `total`, `processes`, `processes_used`, `system`, `atom`, `atom_used`, `binary`, `code`, `ets`. |
| `system` | `process_limit`, `port_count`, `port_limit`, `atom_count`, `atom_limit`, `ets_count`, `schedulers_online`, `run_queue`, `wordsize`. |
| `process_count` | Processes alive at the scan. |
| `reductions` | `total` (this node's counter), `delta` (since the previous sample; `null` on the first and after a sampler restart), `interval_ms` (the time between the two). |
| `top.n` | N (default 10, at most 50). |
| `top.memory`, `top.reductions`, `top.message_queue_len` | The N heaviest processes by that measure (what `recon:proc_count/2` ranks), each with `pid`, `name`, `initial_call`, `current_function`, `status`, `memory`, `reductions`, `reductions_delta`, `message_queue_len`. |
| `top.reductions_rate` | The N processes that did the most work **since the last sample**. Empty on the first. |
| `tree` | Per running application: `{app, vsn, root}`; `root` is a node `{id, state, pid, type, modules, initial_call, memory, message_queue_len, reductions, children, child_count, children_truncated, error}`. `state` is `running`, `restarting`, `undefined` or `dead`; `type` is `supervisor` or `worker`. A supervisor that did not answer has `error: "timeout"` and no children. `tree.truncated` says whether any bound cut something off. `null` (with `tree_dropped_for_size: true`) when the snapshot would have exceeded its size cap. |
| `cost` | `scan_us` (wall time of the scan) and `reductions` (what the sampler process spent). |
| `interval_ms_configured`, `interval_ms_effective` | How often it was asked to sample and how often it does (§5). |
| `dropped_total`, `skipped_ticks_total` | Snapshots dropped by the buffer, and ticks skipped because a scan was still running, as of this snapshot. |

The same numbers feed the downstream tasks: the supervision-tree view reads
`tree`; the mailbox/memory/reduction inspector reads `top.*`; autoscaling and
alerting read `memory`, `system.run_queue`, `reductions` - **there is one
sampler, not one per consumer**.

**Never collected**, on purpose: message contents (`process_info(Pid,
messages)`), process dictionaries, process and supervisor *state*
(`sys:get_state`). They copy data between heaps and can hold secrets. What is
collected is names, initial calls, counters and sizes, plus supervisor child
*ids* - which are chosen by the app author (printed with a depth and length cap).
`unit test: dictionaries_messages_and_state_are_never_collected`. See §8 for
what protects the channel.

## 3. The sampler (`gooey_observe.erl`)

* **Processes**: one pass over `erlang:processes()`, one
  `process_info(Pid, [memory, reductions, message_queue_len])` per process
  (a process that exits mid-scan is skipped), and the top-N lists kept
  incrementally in the same pass as the scan (no list of all processes is ever
  built) - at most N entries per measure, a process that does not beat the
  smallest costs one comparison; equal values are ranked by pid, larger first,
  which is the order `recon:proc_count/2` gives. The full list is never sorted. Details for the
  few processes that make a list (name, initial call via
  `proc_lib:translate_initial_call/1`, current function, status) are looked up
  afterwards.
* **Reduction rates** are computed from the node's own counters, not from
  `erlang:statistics(reductions)`'s "since last call" value: that one is reset by
  *any* caller (an `observer` session included), so it would give wrong numbers
  exactly when someone is looking. Per process the sampler keeps the last
  reading by pid; a process whose counter went *down* is a different process
  that reused the pid (the delta is its whole counter), one that is new counts
  from zero, and the map for the next sample holds only pids alive now, so it
  does not grow.
* **The supervision tree**: from `application:which_applications/0`, each
  application's top process via `application_controller`/`application_master`,
  then `supervisor:which_children/1` recursively. Every call that can block
  runs in a helper process with a timeout (default 500 ms) and a `try`: a busy,
  restarting or wedged supervisor costs at most the timeout, shows up with
  `error: "timeout"`, and its siblings are still walked. `which_children` is
  only sent to a process that is a supervisor (a plain gen_server would crash on
  it). Children that are `restarting`, `undefined` or dead pids are reported as
  such, not assumed. The walk is bounded: 500 nodes in total, 100 children per
  supervisor, depth 12 (`truncated` says when it cut), and a supervisor reachable
  twice is walked once. It returns structure, so a later "supervisor restart
  events" task can diff two snapshots (or this walker can emit diffs) without
  re-walking.
* **Pid reuse and churn**: covered above; a scan during heavy process creation
  and exit is tested (`sampling_a_node_whose_processes_come_and_go_does_not_crash`).

## 4. The agent (`gooey_observe_agent.erl`)

* A **ticker** (`erlang:start_timer`, re-armed on each tick so skew does not
  accumulate) asks a **sampler process** for a snapshot; the sampler does the
  O(processes) scan at low priority in a process of its own. The agent process
  stays responsive while a scan runs (tested with the sampler suspended). A tick
  that arrives while a scan is still running is **skipped and counted**, not
  queued.
* Snapshots are stored encoded (JSON on one line) in a **bounded queue**
  (default 12 = a minute at 5 s). When full the oldest is dropped and
  `dropped` is incremented - and reported in the next snapshot and in every
  reply.
* The sampler runs under a **heap limit** that scales with the process count
  (about 40 words per process, plus 1M words): a runaway scan is killed rather
  than allowed to grow inside the tenant's node. It is restarted; its first
  snapshot has no rates.
* **Wire protocol** (line-based, like the hot-upgrade agent, TCP port 4500 on
  the guest's own link):

  ```
  -> SNAPSHOTS <since_seq> [<max> [<boot_ms>]]
  <- OK count=<n> latest=<seq> oldest=<seq> boot=<ms> dropped=<n> skipped=<n>
  <- <n lines: one JSON snapshot each, oldest first>
  -> SAMPLE                  a fresh snapshot, taken now (also stored)
  -> STATS                   counters only, no scan
  <- FAILED <reason>         for anything else
  ```

  A cursor from a previous life of the node must not hide the new life's first
  snapshots, so the reader sends the `boot_ms` it last saw; if it is not this
  node's (or `since_seq` is beyond `latest`) the cursor is ignored and
  everything buffered is returned.
* `SAMPLE` rides on nothing: a scan already in flight started before the call, so
  the caller waits for the next one.

Configuration (environment of the release; clamped to a cheap range):

| Variable | Default | Range | |
|---|---|---|---|
| `GOOEY_OBSERVE_INTERVAL_MS` | 5000 | 0-3600000 | `0` = only on `SAMPLE` |
| `GOOEY_OBSERVE_TOP_N` | 10 | 1-50 | |
| `GOOEY_OBSERVE_BUFFER` | 12 | 1-1000 | snapshots kept |
| `GOOEY_OBSERVE_CALL_TIMEOUT_MS` | 500 | 10-5000 | per supervisor call |
| `GOOEY_OBSERVE_MAX_TREE_NODES` | 500 | 0-5000 | |
| `GOOEY_OBSERVE_PORT` | 4500 | | must match node-agent's `OBSERVE_AGENT_PORT` |

(`max_duty_percent`, `max_snapshot_bytes`, `max_children_per_supervisor` and
`max_tree_depth` are options of `gooey_observe_agent:start/1`; not exposed as
environment variables because nothing needs to change them per release.)

## 5. Overhead

`scripts/bench-observe.sh` measures one sample, taken the way the agent takes
it (a process of its own, low priority), on nodes of increasing size. WSL2, OTP
28, 16 schedulers; each row is the median of 7 samples (max in the second
column):

| Processes | Scan, median | Scan, max | Sampler reductions | Snapshot size | Sampler memory | Worst delay of a 1 ms ticker elsewhere | Share of one core at a 5 s interval |
|---:|---:|---:|---:|---:|---:|---:|---:|
| 1,000 | 5 ms | 18 ms | 0.18 M | 13 KB | 0.4 MB | 3 ms (idle node: 1) | 0.09% |
| 10,000 | 27 ms | 31 ms | 0.56 M | 13 KB | 4.5 MB | 1 ms (1) | 0.5% |
| 100,000 | 320 ms | 357 ms | 4.4 M | 13 KB | 27 MB | 2 ms (1) | 6.4% |
| 400,000 | 1,275 ms | 1,594 ms | 12.2 M | 13 KB | 78 MB | 4 ms (1) | 25.5% |

Reading it:

* **The cost is the scan: roughly 3 µs per process** (1.1-1.4 µs of it is
  `process_info(Pid, memory)`, the expensive field - `recon:proc_count(memory, N)`
  pays the same). A node of a few thousand processes - the realistic size of a
  small microVM, where the default 128 MB of RAM holds tens of thousands of
  processes at most - costs
  under a tenth of a percent of a core at the 5 s default.
* **The rest of the node barely notices**: the scan holds no lock and suspends
  nothing, and at low priority a 1 ms timer elsewhere on the node was never
  more than 4 ms late (1 ms late on an idle node is the baseline), even while
  scanning 400,000 processes.
* **The snapshot is small and does not grow with the node**: N processes x 4
  lists plus the tree. 13 KB with the default N=10 and a stock OTP tree (at
  N=50 it would be about 50-60 KB; estimated, not measured). Memory is the only thing that grows: the sampler keeps one
  map entry per process for the next sample's rates (200-290 bytes per
  process, 78 MB at 400,000).
* **Choosing the interval is not left to the operator for big nodes.** The
  agent is *duty-cycle governed*: after each scan it makes the next tick no
  sooner than `scan_time / (max_duty_percent / 100)` away - at the default 5%,
  a scan of 320 ms is followed by at least 6.4 s of quiet, one of 1.3 s by at
  least 25 s. Small nodes are sampled at the configured interval; a node with
  hundreds of thousands of processes is sampled less often rather than made to
  spend a quarter of a core watching itself. Each snapshot says both
  (`interval_ms_configured`, `interval_ms_effective`), so a reader knows the
  cadence the data really has.
* Ticks that arrive during a scan are skipped, not queued; the sampler is killed
  (and restarted) if it ever exceeds a heap limit that grows with the process
  count (100 words per process; the sampler's size after a scan is 25-35 words per
  process, the rest is headroom for a collection's copy).

What was **not** measured: the tree walk's cost on a very large tree (it is
bounded at 500 nodes; a stock OTP tree is under 100); CPU on a loaded node doing
real work (the numbers above are on an otherwise idle one, so the cost *to the
tenant's workload* is the ticker figure, not a throughput loss); and any of
this inside a Firecracker guest, where the vCPU is a host thread.

## 6. The control plane's side

* `node_agent_client.observe/…` and `observe_sample/…` call the two routes.
* **`observe/collector`** is supervised, polls every running or draining
  instance on a node that is not unreachable (`list_observable_instances.sql`)
  every 5 s, in a process of its own - a slow node never blocks reading what is
  already held, and polls do not overlap. A poll makes at most 3 requests of 5
  snapshots per VM, so one that fell behind catches up without a request storm.
* **`observe/collector`** writes what it takes from the nodes to Postgres
  (`observe/store`: scalars per snapshot in `observe_samples`, the whole body in
  `observe_snapshots`), and the query API reads from there. The database is the
  record; see [observe-storage.md](observe-storage.md) for the schema, the query
  routes and the measured latency.
* **`observe/sink`** still holds the in-memory side: per VM, the newest 120
  snapshots (ten minutes), for up to 1000 VMs; it forgets VMs that stopped
  running. It gives the collector's bookkeeping: `cursor`, `received`,
  **`lost`** (snapshots the node's buffer dropped before we read them),
  **`restarts`**, `node_dropped`, `last_error`. Snapshots it has not yet handed
  to the database wait there, bounded, so a failed write is retried with the
  next poll.
* Starting late is not a "loss": a VM first read when it already holds snapshot 40
  does not report 39 lost.

## 7. Verification

`scripts/verify-observe.sh` runs the sampler on a node with known contents and
compares what it reports with what `recon`, `observer_backend` and OTP itself
say on the same node at the same moment. It downloads `recon` 2.5.6 (pinned by
sha256, compiled with `erlc`; nothing is added to the project) and exits
non-zero if any comparison is outside its tolerance.

**The ground truth.** The `observer` GUI needs `wx` and a display, which
a headless node does not have. Its data comes from `observer_backend` (the same
module the GUI calls on the node being observed) and the OTP calls above;
`observer_cli`'s process view is built on `recon`. So the comparison is against
`recon:proc_count/2`, `recon:proc_window/3`, `observer_backend:sys_info/0`,
`erlang:memory/0` and an independent walk of the supervision tree. A GUI session
against a dev node reads the same functions.

**The fixture node** (so the exact things can be exact): ten processes holding
distinct heaps of known size; five `sys:suspend`ed gen_servers whose mailboxes
were filled to 900, 700, 500, 300 and 200 messages; three busy loops at
different rates; a real OTP application with a known tree; 300 idle processes.

**Tolerances** - exact where the fixture makes it exact, a stated tolerance
where a live node moves between two readings:

| Compared | Against | Required | Why |
|---|---|---|---|
| mailbox lengths of the top 5 | `recon:proc_count(message_queue_len, 5)` and the numbers filled | **exact**, process by process | suspended processes do not change |
| tree shape | an independent `supervisor:which_children` walk, and the tree built | **exact** (ids, types, states) | nothing restarts |
| top 10 by memory: which processes, in what order | `recon:proc_count(memory, 10)` | **exact**; the ten fixture heaps, largest first | the heaps differ by more than any drift |
| their sizes | recon's | within 5% | a process may allocate between two reads |
| top 10 by cumulative reductions | recon's | at least 8 of 10 shared | the long tail of small processes reorders |
| process count | `erlang:system_info(process_count)` and `observer_backend:sys_info()` | within 5 | the agent's own short-lived helper processes |
| `memory.total` | `erlang:memory(total)` | within 5% | read a few ms apart |
| `memory.processes` | | within 10% | |
| `memory.atom`, `code`, `ets` | | within 2% | nothing allocates them in the fixture |
| `memory.binary` | | within 0.5% *of total memory* | reference-counted binaries are created and freed by the sampler's own encoding and sending, so a relative error on a small number means nothing |
| reduction rates of the busy loops | `recon:proc_window(reductions, 10, 1000)` over the same second | same top three in the same order; each within 30% | two windows that do not start and end at the same instant |

**Result** (WSL2, OTP 28, 16 schedulers; five consecutive runs, 21 of 21
comparisons each): mailbox lengths exact; trees exact; the ten heaviest
processes identical in order to recon's with identical sizes; `memory.total`
within 0.09-0.12% of `erlang:memory/0`; `memory.processes` within 0.1%; atom,
code and ets identical; process count identical; binary memory differs by
0.005% of total; reduction rates within 0.1-2.5% of recon's window. The
tolerances are deliberately much wider than what was observed, because CI
runners are noisier than a quiet dev machine. A deliberately broken sampler
(mailbox length off by one) fails it (checked).

The same comparisons that need no download are unit tests (`gleam test`,
`observe_test`): the exact mailbox of a suspended process (137 messages), the
exact tree, restarting/undefined/dead children, a supervisor that does not
answer, the walk bounds, top-N against a full sort, reduction deltas for new /
reused / vanished pids, buffer overflow, busy ticks, the wire protocol, no
secrets in a snapshot, sampler death, churn.

## 8. Risks, and what is done about each

| Risk | What is done |
|---|---|
| Scan cost on a node with very many processes | The scan is O(processes); §5 has the measured cost. It runs in its own low-priority process; a duty-cycle governor stretches the interval so sampling stays within `max_duty_percent` (5%) of a core; N and the snapshot size are capped. |
| Congesting distribution / net ticks | Not on distribution at all: the guest speaks a line protocol on the VM's own link to node-agent. Nothing is sent unasked. |
| A supervisor that hangs the walk | Every call is guarded by a timeout in a helper process; siblings still walked (tested). |
| Pid reuse breaking reduction deltas | A counter that goes down is treated as a new process (tested). |
| Units | Everything is bytes; words are never reported. |
| Secrets | Dictionaries, message contents and state are never read (tested). **Remote auth is still in the backlog**: the observe port (4500) is an unauthenticated line protocol on the VM's point-to-point link, like the hot-upgrade agent's 4499. What it serves is counters, process names and initial calls, supervisor child ids and application names/versions - not application data - but it does tell a reader what the app is made of. It is reachable only from the host's node-agent (the guest has no other interface) and, beyond that, over the WireGuard mesh through node-agent's own unauthenticated HTTP API. Add authentication on node-agent's API before this carries untrusted tenants. |
| Live comparison against `observer` is never exact | Fixed fixtures decide pass/fail; the live comparison states its tolerances (§7). |
| Headless nodes | The ground truth is `recon` + `observer_backend`, no GUI (§7). |
| A VM booted before this existed has no observe agent | node-agent answers `502` ("could not reach the guest's observe agent"); the collector records it as the VM's `last_error`. It is picked up when that VM is next started from a freshly staged release (a cold deploy or a restart) - not by a hot upgrade of the running VM, which does not change the entrypoint the running BEAM was started with. |

## 9. Not done, and not verified

* **A real Firecracker VM.** There is no `/dev/kvm` here. Verified: the Erlang
  agent on real BEAM nodes (OTP 28 on Linux, 29 on Windows), over a real TCP
  socket; node-agent's relay against a fake guest on a real socket, including
  its HTTP routes; the control plane's decoder against snapshots produced by the
  real agent; the collector against scripted nodes. **Not** verified: the patched
  `entrypoint.sh` actually starting the agent in a booted guest, and the tap-link
  path between node-agent and the guest. Both are the same path the hot-upgrade
  agent already uses, but that is a claim, not a measurement.
* **`recon:proc_window/3`-style on-demand reduction windows** are not built.
  The per-sample `reductions_rate` covers "who is busy now"; a blocking window
  with its own duration would be a new request on the same protocol.
* **Supervisor restart event capture** (a separate task) will want diffs between
  snapshots; the tree is structured for it, but no diffing is built.
* **Live tree view and the inspector** - downstream tasks. Storage and the query
  API are built ([observe-storage.md](observe-storage.md)); the query API has no
  authentication yet.
* **No HTTP route on the control plane** exposes the collector yet (`api.gleam`
  is still a placeholder); readers use `collector.latest/history/info`.
