-- Stores what the collector took from the nodes: one JSON array, one element
-- per snapshot, with its scalars and its whole body (see observe/store.gleam
-- for the shape). All three tables in one statement, so a snapshot is either
-- in all of them or in none.
--
-- A snapshot already stored (same vm, boot and seq) is left as it is: after a
-- control-plane restart the collector fetches some of them again, and that
-- must add nothing. The rollups are added to from the samples this statement
-- actually inserted (`returning` leaves out the conflicts), so a snapshot
-- written twice is counted once there too.
with input as (
  select *
  from jsonb_to_recordset($1::jsonb) as r(
    vm_id text,
    boot_ms bigint,
    seq bigint,
    taken_at_ms bigint,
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
    body jsonb
  )
),
samples as (
  insert into observe_samples (
    vm_id, boot_ms, seq, taken_at,
    memory_total, memory_processes, memory_binary, memory_ets,
    process_count, run_queue, port_count, reductions_delta,
    max_message_queue_len, scan_us, interval_ms_effective,
    dropped_total, skipped_ticks_total
  )
  select
    vm_id, boot_ms, seq, timestamp 'epoch' + taken_at_ms * interval '1 millisecond',
    memory_total, memory_processes, memory_binary, memory_ets,
    process_count, run_queue, port_count, reductions_delta,
    max_message_queue_len, scan_us, interval_ms_effective,
    dropped_total, skipped_ticks_total
  from input
  on conflict do nothing
  returning *
),
rollups as (
  insert into observe_rollups (
    vm_id, period_ms, bucket, samples,
    memory_total_sum, memory_total_n, memory_total_max,
    memory_processes_sum, memory_processes_n, memory_processes_max,
    memory_binary_sum, memory_binary_n, memory_binary_max,
    memory_ets_sum, memory_ets_n, memory_ets_max,
    process_count_sum, process_count_n, process_count_max,
    run_queue_sum, run_queue_n, run_queue_max,
    port_count_sum, port_count_n, port_count_max,
    reductions_delta_sum, reductions_delta_n, reductions_delta_max,
    max_message_queue_len_sum, max_message_queue_len_n, max_message_queue_len_max,
    scan_us_sum, scan_us_n, scan_us_max,
    interval_ms_effective_sum, interval_ms_effective_n, interval_ms_effective_max,
    dropped_total_sum, dropped_total_n, dropped_total_max,
    skipped_ticks_total_sum, skipped_ticks_total_n, skipped_ticks_total_max
  )
  select
    s.vm_id,
    p.period_ms,
    date_bin(p.period_ms * interval '1 millisecond', s.taken_at, timestamp 'epoch'),
    count(*),
    coalesce(sum(s.memory_total), 0), count(s.memory_total), max(s.memory_total),
    coalesce(sum(s.memory_processes), 0), count(s.memory_processes), max(s.memory_processes),
    coalesce(sum(s.memory_binary), 0), count(s.memory_binary), max(s.memory_binary),
    coalesce(sum(s.memory_ets), 0), count(s.memory_ets), max(s.memory_ets),
    coalesce(sum(s.process_count), 0), count(s.process_count), max(s.process_count),
    coalesce(sum(s.run_queue), 0), count(s.run_queue), max(s.run_queue),
    coalesce(sum(s.port_count), 0), count(s.port_count), max(s.port_count),
    coalesce(sum(s.reductions_delta), 0), count(s.reductions_delta), max(s.reductions_delta),
    coalesce(sum(s.max_message_queue_len), 0), count(s.max_message_queue_len), max(s.max_message_queue_len),
    coalesce(sum(s.scan_us), 0), count(s.scan_us), max(s.scan_us),
    coalesce(sum(s.interval_ms_effective), 0), count(s.interval_ms_effective), max(s.interval_ms_effective),
    coalesce(sum(s.dropped_total), 0), count(s.dropped_total), max(s.dropped_total),
    coalesce(sum(s.skipped_ticks_total), 0), count(s.skipped_ticks_total), max(s.skipped_ticks_total)
  from samples as s
  cross join (values (60000::bigint), (600000::bigint), (3600000::bigint)) as p(period_ms)
  group by 1, 2, 3
  on conflict (vm_id, period_ms, bucket) do update set
    samples = observe_rollups.samples + excluded.samples,
    memory_total_sum = observe_rollups.memory_total_sum + excluded.memory_total_sum,
    memory_total_n = observe_rollups.memory_total_n + excluded.memory_total_n,
    memory_total_max = greatest(observe_rollups.memory_total_max, excluded.memory_total_max),
    memory_processes_sum = observe_rollups.memory_processes_sum + excluded.memory_processes_sum,
    memory_processes_n = observe_rollups.memory_processes_n + excluded.memory_processes_n,
    memory_processes_max = greatest(observe_rollups.memory_processes_max, excluded.memory_processes_max),
    memory_binary_sum = observe_rollups.memory_binary_sum + excluded.memory_binary_sum,
    memory_binary_n = observe_rollups.memory_binary_n + excluded.memory_binary_n,
    memory_binary_max = greatest(observe_rollups.memory_binary_max, excluded.memory_binary_max),
    memory_ets_sum = observe_rollups.memory_ets_sum + excluded.memory_ets_sum,
    memory_ets_n = observe_rollups.memory_ets_n + excluded.memory_ets_n,
    memory_ets_max = greatest(observe_rollups.memory_ets_max, excluded.memory_ets_max),
    process_count_sum = observe_rollups.process_count_sum + excluded.process_count_sum,
    process_count_n = observe_rollups.process_count_n + excluded.process_count_n,
    process_count_max = greatest(observe_rollups.process_count_max, excluded.process_count_max),
    run_queue_sum = observe_rollups.run_queue_sum + excluded.run_queue_sum,
    run_queue_n = observe_rollups.run_queue_n + excluded.run_queue_n,
    run_queue_max = greatest(observe_rollups.run_queue_max, excluded.run_queue_max),
    port_count_sum = observe_rollups.port_count_sum + excluded.port_count_sum,
    port_count_n = observe_rollups.port_count_n + excluded.port_count_n,
    port_count_max = greatest(observe_rollups.port_count_max, excluded.port_count_max),
    reductions_delta_sum = observe_rollups.reductions_delta_sum + excluded.reductions_delta_sum,
    reductions_delta_n = observe_rollups.reductions_delta_n + excluded.reductions_delta_n,
    reductions_delta_max = greatest(observe_rollups.reductions_delta_max, excluded.reductions_delta_max),
    max_message_queue_len_sum = observe_rollups.max_message_queue_len_sum + excluded.max_message_queue_len_sum,
    max_message_queue_len_n = observe_rollups.max_message_queue_len_n + excluded.max_message_queue_len_n,
    max_message_queue_len_max = greatest(observe_rollups.max_message_queue_len_max, excluded.max_message_queue_len_max),
    scan_us_sum = observe_rollups.scan_us_sum + excluded.scan_us_sum,
    scan_us_n = observe_rollups.scan_us_n + excluded.scan_us_n,
    scan_us_max = greatest(observe_rollups.scan_us_max, excluded.scan_us_max),
    interval_ms_effective_sum = observe_rollups.interval_ms_effective_sum + excluded.interval_ms_effective_sum,
    interval_ms_effective_n = observe_rollups.interval_ms_effective_n + excluded.interval_ms_effective_n,
    interval_ms_effective_max = greatest(observe_rollups.interval_ms_effective_max, excluded.interval_ms_effective_max),
    dropped_total_sum = observe_rollups.dropped_total_sum + excluded.dropped_total_sum,
    dropped_total_n = observe_rollups.dropped_total_n + excluded.dropped_total_n,
    dropped_total_max = greatest(observe_rollups.dropped_total_max, excluded.dropped_total_max),
    skipped_ticks_total_sum = observe_rollups.skipped_ticks_total_sum + excluded.skipped_ticks_total_sum,
    skipped_ticks_total_n = observe_rollups.skipped_ticks_total_n + excluded.skipped_ticks_total_n,
    skipped_ticks_total_max = greatest(observe_rollups.skipped_ticks_total_max, excluded.skipped_ticks_total_max)
)
insert into observe_snapshots (vm_id, boot_ms, seq, taken_at, body)
select vm_id, boot_ms, seq, timestamp 'epoch' + taken_at_ms * interval '1 millisecond', body
from input
on conflict do nothing;
