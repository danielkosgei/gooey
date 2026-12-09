--- migration:up

-- Runtime-health time series: one row per snapshot a node produced (see
-- docs/observe-storage.md). Holds only the scalars the time-series and fleet
-- queries read; the whole snapshot, tree included, is in `observe_snapshots`.
--
-- `vm_id` is the instance's id as a string, not a foreign key: history should
-- outlive the instance row (a deleted VM's samples expire by retention, they
-- are not cascaded away).
--
-- `taken_at` is the node's clock when it sampled, which is what time queries
-- order by. `received_at` is when the control plane stored it, so the gap
-- between the two shows how far behind a node's data is.
create table observe_samples (
  vm_id text not null,
  boot_ms bigint not null,
  seq bigint not null,
  taken_at timestamp not null,
  received_at timestamp not null default (now() at time zone 'utc'),
  memory_total bigint,
  memory_processes bigint,
  memory_binary bigint,
  memory_ets bigint,
  process_count integer,
  run_queue integer,
  port_count integer,
  reductions_delta bigint,
  max_message_queue_len integer,
  scan_us integer,
  interval_ms_effective integer,
  dropped_total bigint,
  skipped_ticks_total bigint,
  primary key (vm_id, boot_ms, seq)
);

-- Per-VM time ranges (series, fleet latest) ... The collector writes one row
-- per VM per tick, so one VM's rows are spread over the whole table, a page
-- per sample. The index carries the metrics, so a VM's range is read from a
-- few contiguous index pages instead (an index-only scan: the table is
-- append-only, so vacuum keeps the visibility map current).
create index observe_samples_by_vm_time on observe_samples (vm_id, taken_at)
  include (
    memory_total, memory_processes, memory_binary, memory_ets,
    process_count, run_queue, port_count, reductions_delta,
    max_message_queue_len, scan_us, interval_ms_effective,
    dropped_total, skipped_ticks_total
  );
-- ... and time-only range deletes (retention).
create index observe_samples_by_time on observe_samples (taken_at);

-- The full snapshot as the node sent it (`body`), kept for a shorter horizon
-- than the samples: a few KB to tens of KB each, against ~150 bytes of scalars.
create table observe_snapshots (
  vm_id text not null,
  boot_ms bigint not null,
  seq bigint not null,
  taken_at timestamp not null,
  body jsonb not null,
  primary key (vm_id, boot_ms, seq)
);

create index observe_snapshots_by_time on observe_snapshots (taken_at);

--- migration:down

drop table observe_snapshots;
drop table observe_samples;

--- migration:end
