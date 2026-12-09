-- One VM's samples in `[$3, $4)` (unix ms), grouped into buckets `$2` ms
-- wide, each metric as its average and its maximum over the bucket. Buckets
-- are aligned to the epoch, so two requests with the same step line up.
-- Only buckets that have samples come back; the caller fills in the rest.
--
-- `$5` is the rollup period to read whole periods from (60000, 600000 or
-- 3600000; see the observe_rollups migration), or 0 to read raw samples
-- only. It must divide `$2`, so every period falls in exactly one bucket. The
-- periods that lie wholly inside the window come from `observe_rollups`; the
-- partial ones at either end come from `observe_samples`. The averages are
-- sum / count in both cases, so the answer is the same whichever period is
-- used.
with bounds as (
  select
    timestamp 'epoch' + $3::bigint * interval '1 millisecond' as window_from,
    timestamp 'epoch' + $4::bigint * interval '1 millisecond' as window_to,
    case when $5::bigint > 0
      then timestamp 'epoch' + (($3::bigint + $5::bigint - 1) / $5::bigint) * $5::bigint * interval '1 millisecond'
      else timestamp 'epoch' + $4::bigint * interval '1 millisecond'
    end as whole_from,
    case when $5::bigint > 0
      then timestamp 'epoch' + ($4::bigint / $5::bigint) * $5::bigint * interval '1 millisecond'
      else timestamp 'epoch' + $4::bigint * interval '1 millisecond'
    end as whole_to
),
-- The rest of the window, read from the samples: before the first whole
-- period, and after the last (all of it when there is no whole period). Two
-- plain ranges, so each is an index-only scan of `observe_samples_by_vm_time`.
ranges as (
  select b.window_from as lo, least(b.whole_from, b.window_to) as hi
  from bounds as b
  union all
  select greatest(b.whole_to, b.whole_from), b.window_to
  from bounds as b
),
parts as (
  -- Whole periods, from the rollups.
  select
    r.bucket as at,
    r.samples,
    r.memory_total_sum, r.memory_total_n, r.memory_total_max,
    r.memory_processes_sum, r.memory_processes_n, r.memory_processes_max,
    r.memory_binary_sum, r.memory_binary_n, r.memory_binary_max,
    r.memory_ets_sum, r.memory_ets_n, r.memory_ets_max,
    r.process_count_sum, r.process_count_n, r.process_count_max,
    r.run_queue_sum, r.run_queue_n, r.run_queue_max,
    r.port_count_sum, r.port_count_n, r.port_count_max,
    r.reductions_delta_sum, r.reductions_delta_n, r.reductions_delta_max,
    r.max_message_queue_len_sum, r.max_message_queue_len_n, r.max_message_queue_len_max,
    r.scan_us_sum, r.scan_us_n, r.scan_us_max,
    r.interval_ms_effective_sum, r.interval_ms_effective_n, r.interval_ms_effective_max,
    r.dropped_total_sum, r.dropped_total_n, r.dropped_total_max,
    r.skipped_ticks_total_sum, r.skipped_ticks_total_n, r.skipped_ticks_total_max
  from observe_rollups as r
  cross join bounds as b
  where r.vm_id = $1
    and r.period_ms = $5::bigint
    and r.bucket >= b.whole_from
    and r.bucket < b.whole_to
  union all
  select
    s.taken_at,
    1,
    s.memory_total, (s.memory_total is not null)::int, s.memory_total,
    s.memory_processes, (s.memory_processes is not null)::int, s.memory_processes,
    s.memory_binary, (s.memory_binary is not null)::int, s.memory_binary,
    s.memory_ets, (s.memory_ets is not null)::int, s.memory_ets,
    s.process_count, (s.process_count is not null)::int, s.process_count,
    s.run_queue, (s.run_queue is not null)::int, s.run_queue,
    s.port_count, (s.port_count is not null)::int, s.port_count,
    s.reductions_delta, (s.reductions_delta is not null)::int, s.reductions_delta,
    s.max_message_queue_len, (s.max_message_queue_len is not null)::int, s.max_message_queue_len,
    s.scan_us, (s.scan_us is not null)::int, s.scan_us,
    s.interval_ms_effective, (s.interval_ms_effective is not null)::int, s.interval_ms_effective,
    s.dropped_total, (s.dropped_total is not null)::int, s.dropped_total,
    s.skipped_ticks_total, (s.skipped_ticks_total is not null)::int, s.skipped_ticks_total
  from ranges as g
  join observe_samples as s
    on s.vm_id = $1
    and s.taken_at >= g.lo
    and s.taken_at < g.hi
)
select
  (extract(epoch from date_bin($2::bigint * interval '1 millisecond', at, timestamp 'epoch')) * 1000)::bigint as bucket_ms,
  sum(samples)::bigint as samples,
  (sum(memory_total_sum)::numeric / nullif(sum(memory_total_n), 0))::float8 as "memory_total_avg?",
  max(memory_total_max) as "memory_total_max?",
  (sum(memory_processes_sum)::numeric / nullif(sum(memory_processes_n), 0))::float8 as "memory_processes_avg?",
  max(memory_processes_max) as "memory_processes_max?",
  (sum(memory_binary_sum)::numeric / nullif(sum(memory_binary_n), 0))::float8 as "memory_binary_avg?",
  max(memory_binary_max) as "memory_binary_max?",
  (sum(memory_ets_sum)::numeric / nullif(sum(memory_ets_n), 0))::float8 as "memory_ets_avg?",
  max(memory_ets_max) as "memory_ets_max?",
  (sum(process_count_sum)::numeric / nullif(sum(process_count_n), 0))::float8 as "process_count_avg?",
  max(process_count_max) as "process_count_max?",
  (sum(run_queue_sum)::numeric / nullif(sum(run_queue_n), 0))::float8 as "run_queue_avg?",
  max(run_queue_max) as "run_queue_max?",
  (sum(port_count_sum)::numeric / nullif(sum(port_count_n), 0))::float8 as "port_count_avg?",
  max(port_count_max) as "port_count_max?",
  (sum(reductions_delta_sum)::numeric / nullif(sum(reductions_delta_n), 0))::float8 as "reductions_delta_avg?",
  max(reductions_delta_max) as "reductions_delta_max?",
  (sum(max_message_queue_len_sum)::numeric / nullif(sum(max_message_queue_len_n), 0))::float8 as "max_message_queue_len_avg?",
  max(max_message_queue_len_max) as "max_message_queue_len_max?",
  (sum(scan_us_sum)::numeric / nullif(sum(scan_us_n), 0))::float8 as "scan_us_avg?",
  max(scan_us_max) as "scan_us_max?",
  (sum(interval_ms_effective_sum)::numeric / nullif(sum(interval_ms_effective_n), 0))::float8 as "interval_ms_effective_avg?",
  max(interval_ms_effective_max) as "interval_ms_effective_max?",
  (sum(dropped_total_sum)::numeric / nullif(sum(dropped_total_n), 0))::float8 as "dropped_total_avg?",
  max(dropped_total_max) as "dropped_total_max?",
  (sum(skipped_ticks_total_sum)::numeric / nullif(sum(skipped_ticks_total_n), 0))::float8 as "skipped_ticks_total_avg?",
  max(skipped_ticks_total_max) as "skipped_ticks_total_max?"
from parts
group by 1
order by 1;
