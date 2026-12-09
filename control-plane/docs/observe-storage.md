# Observability storage and query API

Where the runtime health of tenant BEAM nodes is kept once the collector has
it, and how the web UI reads it. The data itself (what a snapshot holds, how
the guest samples it, how it reaches the control plane) is
[node-observability.md](node-observability.md).

```
 guest agent ──► node-agent ──► observe/collector ──► observe/store ──► Postgres
 (snapshot every 5 s)            (poll every 5 s)      one statement:     observe_samples
                                                       three tables       observe_rollups
                                                                          observe_snapshots
                                                                              │
                         web UI ◄── observe/http (cowboy) ◄── observe/query ◄─┘
                                 JSON polls + SSE stream
```

## 1. What is stored

A snapshot is a few KB to tens of KB of JSON (the supervision tree and the
top-N process lists are most of it); its scalars are about 150 bytes. Queries
over time need only the scalars, and the bodies are only interesting while
they are recent. So there are three tables, all written in the same statement
(`persistence/sql/observe_store.sql`), so a snapshot is in all of them or in
none:

| Table | One row per | Holds | Kept |
|---|---|---|---|
| `observe_samples` | snapshot | 13 scalars: memory (total, processes, binary, ets), process count, run queue, port count, reductions since the last sample, largest mailbox among the top processes, scan cost, effective interval, the node's dropped and skipped counters | 7 days |
| `observe_rollups` | VM, period, period-aligned bucket (periods: a minute, ten minutes, an hour) | per metric: sum, number of samples that had it, maximum | 7 days |
| `observe_snapshots` | snapshot | the whole body, as `jsonb` | 1 hour |

* **Keys.** A snapshot is identified by `(vm_id, boot_ms, seq)`: `seq` counts
  from 1 again when the node restarts, `boot_ms` tells the lives apart. A
  write of a snapshot already stored changes nothing, including the rollups
  (they are added to from the `returning` of the sample insert, which leaves
  out conflicts). The collector relies on this: after a failed write, or a
  control-plane restart, it may send the same snapshots again.
* **`vm_id` is text, not a foreign key.** History outlives the instance row; a
  deleted VM's data ages out by retention.
* **Time** is the node's clock at sampling (`taken_at`, a UTC `timestamp`);
  `received_at` on the samples is when the control plane stored it, so the gap
  shows how far behind a node's data is.
* **Retention** runs in the collector on its own timer (hourly):
  `store.prune` deletes samples and rollups older than 7 days, bodies older
  than an hour. Every query window is clamped to the 7 days, so a rollup is
  never needed after its period began before the cutoff: the partial period at
  the start of a window is read from the samples.
* **Failed writes.** The collector writes once per poll, after the poll. What
  could not be written waits in memory (bounded at 20 000 snapshots, oldest
  dropped first, with a log line) and goes with the next write. The in-memory
  `observe/sink` still keeps the newest ten minutes per VM and the per-VM
  bookkeeping (gaps, restarts, last error); it is no longer the record.

### Locality

The collector writes one row per VM per tick, so neighbouring rows belong to
different VMs and one VM's history is spread over the whole table: reading
it from the heap costs a page per sample. Measured on the benchmark's data,
an hour of one VM read 625 samples from 608 pages, mostly not in cache, and
the tail latency showed it (§4). So the per-VM index on `observe_samples`
**includes the 13 metrics**: a VM's hour is a few contiguous index pages, read
by an index-only scan (the table is append-only, so vacuum keeps the visibility
map current and only the newest rows go to the heap). It costs index space
(the samples' index is about the size of the table) and nothing at query time.

### Rollups

A series over a week is 120 960 samples per VM at the default 5 s interval, too
many to read per request even contiguously. `observe_rollups` keeps, for each
VM, minute, ten minutes and hour, each metric's sum, count and maximum. A
series reads the rollups of the longest period that divides its step
(`store.rollup_period`), or the samples when none does. The periods lying
wholly inside the window come from the rollups, the partial periods at either
end from the samples, and everything is then bucketed by the step as before.
Averages are `sum / count` both ways, so **the answer is the same whichever
path is taken**, to the last digit; `store_test` checks this on a window with
partial periods at both ends, for raw, minute, ten-minute and hour reads.

The query API's default step (about 240 buckets) is rounded up to whole
minutes, ten minutes or hours once it is at least that long, so a default
series reads at most about 2 400 rollup rows (a 40-hour window of minutes),
however long the window. A caller that asks for an odd step over a long window
(say 90 s over a week) still gets a correct answer, from the samples, slowly.

Rollup rows are not covered by an index the way samples are: the current
minute's row is updated with every sample, and an index carrying the metrics
would turn each of those updates into an index insertion.

## 2. The query API

Served by `observe/http` (cowboy) on `CONTROL_PLANE_OBSERVE_BIND`:
`CONTROL_PLANE_OBSERVE_PORT`, by default **127.0.0.1:4600**. Routing and
replies are `observe/query`, pure functions of the path, the query string and
the clock, so they are tested without a socket. All routes are `GET`; every
reply is JSON; errors are `{"error": "..."}` with 400, 404, 405 or 503.

| Route | Parameters | Reply |
|---|---|---|
| `/observe/vms` | `window_ms` (1000..604800000, default 300000) | `{"window_ms", "vms": [{"vm_id", "boot_ms", "seq", "taken_at_ms", "metrics": {name: int or null}}]}`: each VM that sampled within the window, at its newest sample |
| `/observe/vms/:vm/series` | `from`, `to` (unix ms; default the last hour), `step` (ms), `metrics` (comma-separated names) | `{"vm_id", "from_ms", "to_ms", "step_ms", "buckets": [{"at_ms", "samples", "metrics": {name: {"avg", "max"}}}]}`: only buckets with samples |
| `/observe/vms/:vm/latest` | | the newest snapshot body, as the node sent it; 404 if none |
| `/observe/vms/:vm/snapshots` | `limit` (1..100, default 10) | `{"vm_id", "cursor", "snapshots": [...]}`: the newest `limit`, oldest first |
| `/observe/vms/:vm/snapshots` | `boot`, `after`, `limit` (1..200, default 50) | the snapshots after the cursor `(boot, after)`, oldest first, and the `cursor` to send next time |
| `/observe/vms/:vm/events` | header `Last-Event-ID` | a server-sent event stream, below |
| `/observe/vms/:vm/live` | a WebSocket upgrade | live snapshots of a watched VM, about once a second: §3, "Watching" |

**Polling.** A client keeps the `cursor` it was given and asks for
`snapshots?boot=..&after=..`. A restart is not a special case: a cursor from
the node's previous life reads on into the new one in order, because the order
is `(boot_ms, seq)`.

**Subscribing.** `/events` is `text/event-stream`. Each event is one snapshot:
`id: <boot_ms>.<seq>`, `event: snapshot`, `data: <body>`. Without
`Last-Event-ID` the stream starts after the newest snapshot (a new subscriber
gets what happens next, not the history); with it, after that snapshot, so
`EventSource`'s automatic reconnect resumes where it stopped. The stream checks
for new snapshots every 2 s, sends a comment every 15 s when idle, and ends
after 15 minutes (the client reconnects). Each stream is one cowboy connection
process; the cursor logic is `query.events_start/events_step`, the same code
the polling route uses.

**Not built:** authentication. The listener binds to 127.0.0.1 unless
`CONTROL_PLANE_OBSERVE_BIND` says otherwise, and must not be exposed until the
API has auth: it tells a reader what every tenant app is made of (process and
application names, tree shape).

## 3. How fresh is it

From a change on a node to the API: up to one guest interval (5 s) until the
node samples it, up to one collector poll (5 s) until it is stored, and for an
SSE client up to one stream check (2 s). So 12 s at worst, about 6 s on
average. That is fine for history, and too slow to watch a process crash and
restart, so a VM someone is watching is sampled on its own path:

### Watching

`observe/watch` is an actor that keeps, per VM, who is watching it: the
WebSocket connections on `/observe/vms/:vm/live`. While a VM has at least one,
it asks the VM's node-agent for a snapshot taken now
(`GET /vms/:id/observe/sample`, the guest agent's `SAMPLE`) and sends it to
every watcher, then does it again an interval later: **1 s**, measured from
when the request started. Nobody watching, no requests: the VM is back to its
own 5 s clock and the collector.

* **Frames** are JSON text, one per message:
  `{"type": "snapshot", "source": "live" | "stored", "vm_id", "interval_ms", "snapshot": {...}}`,
  or `{"type": "error", "vm_id", "error"}` when the VM is not running on a
  reachable node or its agent did not answer (sampling goes on, so a VM that
  comes back is picked up). A new watcher is sent the newest live frame at
  once, or the newest stored snapshot (`source: "stored"`) if there is none
  yet, so its view is not empty while the first sample is taken.
* **Cost.** One sample per watched VM per interval, whatever the number of
  watchers. A sample on request is a full scan, which the guest's own
  duty-cycle governor does not limit, so the same budget is kept here: the
  next request waits at least `scan_us * 100 / 5` (5% of a core). A node
  whose scan takes 50 ms is still sampled every second; one whose scan takes
  320 ms (about 100,000 processes) every 6.4 s, and each frame says the
  interval in force.
* **Failures.** A sampler is a process of its own, monitored: one that
  crashes or hangs is a failed sample, never a watch stuck forever. Watchers
  are monitored too, so a closed tab stops the sampling.
* **Origin.** A browser lets any page open a WebSocket to any host, and the
  API has no authentication, so `/live` accepts a socket opened by a page only
  if the page is from this same host and port (its `Origin`). Clients that
  are not browsers send no `Origin` and are let through, as for the rest of
  the API.

From a crash on the node to the browser is then at most one interval plus a
sample's round trip. The web UI's end-to-end test (`web/e2e/`) measures it on
a real BEAM node: under 1.1 s (budget 2 s); see `web/README.md`.

The same listener serves the web UI from `CONTROL_PLANE_WEB_ROOT` when that
names a directory (the built `web/dist`), so the UI, the API and the socket
share one origin.

## 4. Latency, 50 VMs

`scripts/bench_observe_query.sh` seeds a database of its own (`gooey_bench`)
with 50 simulated VMs, each with 7 days of samples at 5 s (6 048 000 rows,
inserted time-major the way the collector writes them) and their rollups, and
the last hour of snapshot bodies (36 000). The body is a real one, taken by
the guest sampler on a node of 2000 processes and copied to every VM. After the
load it vacuums and checkpoints, which is what autovacuum and the checkpointer
do continuously for the collector's trickle of inserts; without that the run
measures Postgres digesting its own 6-million-row load (index-only scans visit
the heap until vacuum has run, and WAL checkpoints ran through the whole
measurement). It then starts the API on 127.0.0.1 and times each route end to
end over HTTP with an Erlang client (connect to last byte): 200 requests one at
a time and 200 ten at a time, after 20 warm-up requests, each for a random VM.
The SSE row is the time from connecting to having the first whole event, for a
client resuming 60 snapshots back. (Requests are not timed with curl: on
Windows a shell and a curl per request cost more than the request and compete
with the server for CPU.)

**What a query costs the database** (`EXPLAIN (ANALYZE, BUFFERS)` on the
seeded data, one VM, the step the API picks by default). This does not move
with machine load, and it is what the covering index and the rollups are for:

| Query | Read from | Pages touched | Execution |
|---|---|---|---|
| series, last hour (step 15 s) | samples, index-only (0 heap fetches) | 30 | 2.2 ms |
| series, last 24 h (step 6 min) | minute rollups | 1 455 | 5.6 ms |
| series, 7 days (step 50 min) | ten-minute rollups | 1 031 | 5.8 ms |
| *series, 7 days from minute rollups (before the ten-minute period)* | | *10 169, 8 711 of them from disk* | *90.6 ms* |
| *series, 1 hour from the heap (before the covering index)* | | *616* | |
| latest body | snapshots, primary key | 3 | < 1 ms |
| fleet (newest sample per VM, 15 min) | samples | 38 | < 1 ms |

**End to end** (ms; Windows 11, 16 cores, OTP 29, Postgres 17 in Docker
Desktop's VM, API and client on the same host, the host otherwise at about
25% CPU):

| endpoint | conc | p50 | p95 | p99 | max |
|---|---|---|---|---|---|
| fleet | 1 | 18.0 | 19.9 | 22.8 | 27.6 |
| fleet | 10 | 30.4 | 39.9 | 41.7 | 44.4 |
| series 1 h | 1 | 13.2 | 15.4 | 20.4 | 24.5 |
| series 1 h | 10 | 28.0 | 35.0 | 39.0 | 41.2 |
| series 24 h | 1 | 14.8 | 17.2 | 20.6 | 21.3 |
| series 24 h | 10 | 29.2 | 37.7 | 39.5 | 40.0 |
| series 7 d | 1 | 13.7 | 17.9 | 20.6 | 24.2 |
| series 7 d | 10 | 26.5 | 36.1 | 38.9 | 40.1 |
| latest | 1 | 1.8 | 2.4 | 3.0 | 9.8 |
| latest | 10 | 2.9 | 4.9 | 12.3 | 12.3 |
| snapshots, 50 bodies | 1 | 10.9 | 12.8 | 13.5 | 17.2 |
| snapshots, 50 bodies | 10 | 37.5 | 50.5 | 56.6 | 61.7 |
| SSE, first event | 1 | 10.9 | 14.3 | 19.0 | 28.5 |
| SSE, first event | 10 | 43.3 | 58.7 | 62.9 | 67.5 |

No request failed (0 non-200 of 2 800). **Every route is under 200 ms at p99,
and every single request was**: the slowest of the 2 800 took 68 ms (the
first SSE event with ten clients). With ten clients at once the times are
mostly queueing for the pool and the cores, not the queries, whose cost is the
table above.

Load on the host matters more than the database here. An earlier run with the
host at about 77% CPU from unrelated work (an Android emulator) had the same
p50s within a few ms but tails of 300-1 100 ms at p99, on queries whose
database cost had not changed; `latest`, a 3-page lookup, measured 240 ms at
p50 with ten clients. A control plane sharing its cores with busy neighbours
should expect that.

History, for anyone retuning: the first version read series from the samples
heap only; seeded VM by VM (each VM's rows packed together) its 7-day series
measured p50 145 / p99 193 ms with one client and p50 324 ms with ten, and it
would have been much worse with the real, time-major layout, which is what led
to the covering index and the rollups.

## 5. Files

* `priv/migrations/20261209120000-create_observe_tables.sql` (samples with
  the covering index, snapshots),
  `20261209130000-create_observe_rollups.sql`
* `src/control_plane/persistence/sql/observe_*.sql` (squirrel)
* `src/control_plane/observe/store.gleam`: writes, reads, retention
* `src/control_plane/observe/snapshot_encode.gleam`: a snapshot back to JSON
  for the `body` column
* `src/control_plane/observe/query.gleam`: the routes
* `src/control_plane/observe/http.gleam`, `control_plane_observe_http.erl`:
  the listener, the event stream, the `/live` WebSocket and the web UI files
* `src/control_plane/observe/collector.gleam`: writing after each poll,
  retrying, pruning
* `src/control_plane/observe/watch.gleam`, `control_plane_observe_watch_ffi.erl`:
  sampling watched VMs every second, and the frames the `/live` socket sends
* `scripts/bench_observe_query.sh`, `scripts/bench_observe_query_serve.erl`:
  the benchmark
