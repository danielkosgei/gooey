--- migration:up

-- Per-VM rollups of `observe_samples`, so a long series reads at most a few
-- thousand rows instead of every sample (docs/observe-storage.md, "Rollups").
-- One row per VM, period and period-aligned bucket; three periods, a minute,
-- ten minutes and an hour (`period_ms` 60000, 600000 and 3600000).
--
-- Each metric keeps its sum, the number of samples that had it (`_n`), and its
-- maximum, so an average over any set of whole periods is exact:
-- sum(_sum) / sum(_n). `observe_store.sql` adds to these rows in the same
-- statement that inserts the samples, from the samples it actually inserted,
-- so a rollup always agrees with the samples in its bucket.
create table observe_rollups (
  vm_id text not null,
  period_ms bigint not null,
  bucket timestamp not null,
  samples integer not null,
  memory_total_sum bigint not null,
  memory_total_n integer not null,
  memory_total_max bigint,
  memory_processes_sum bigint not null,
  memory_processes_n integer not null,
  memory_processes_max bigint,
  memory_binary_sum bigint not null,
  memory_binary_n integer not null,
  memory_binary_max bigint,
  memory_ets_sum bigint not null,
  memory_ets_n integer not null,
  memory_ets_max bigint,
  process_count_sum bigint not null,
  process_count_n integer not null,
  process_count_max integer,
  run_queue_sum bigint not null,
  run_queue_n integer not null,
  run_queue_max integer,
  port_count_sum bigint not null,
  port_count_n integer not null,
  port_count_max integer,
  reductions_delta_sum bigint not null,
  reductions_delta_n integer not null,
  reductions_delta_max bigint,
  max_message_queue_len_sum bigint not null,
  max_message_queue_len_n integer not null,
  max_message_queue_len_max integer,
  scan_us_sum bigint not null,
  scan_us_n integer not null,
  scan_us_max integer,
  interval_ms_effective_sum bigint not null,
  interval_ms_effective_n integer not null,
  interval_ms_effective_max integer,
  dropped_total_sum bigint not null,
  dropped_total_n integer not null,
  dropped_total_max bigint,
  skipped_ticks_total_sum bigint not null,
  skipped_ticks_total_n integer not null,
  skipped_ticks_total_max bigint,
  primary key (vm_id, period_ms, bucket)
);

-- Time-only range deletes (retention).
create index observe_rollups_by_bucket on observe_rollups (bucket);

--- migration:down

drop table observe_rollups;

--- migration:end
