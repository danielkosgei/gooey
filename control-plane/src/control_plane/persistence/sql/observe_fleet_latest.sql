-- The newest sample of every VM that has sampled since `$1` (unix ms): the
-- fleet overview. A VM that has gone quiet drops out of it.
select distinct on (vm_id)
  vm_id,
  boot_ms,
  seq,
  (extract(epoch from taken_at) * 1000)::bigint as taken_at_ms,
  memory_total,
  memory_processes,
  memory_binary,
  memory_ets,
  process_count,
  run_queue,
  port_count,
  reductions_delta,
  max_message_queue_len,
  scan_us,
  interval_ms_effective,
  dropped_total,
  skipped_ticks_total
from observe_samples
where taken_at >= timestamp 'epoch' + $1::bigint * interval '1 millisecond'
order by vm_id, taken_at desc;
