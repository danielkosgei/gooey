#!/usr/bin/env bash
# Latency of the observability query API (observe/query over observe/http)
# against a seeded database: BENCH_VMS simulated VMs (default 50), each with 7
# days of samples at 5 s and the last hour of snapshot bodies. Every endpoint
# is hit BENCH_REQUESTS times at concurrency 1 and 10; each request is timed by
# an Erlang client (bench_observe_query_serve.erl), end to end over HTTP on
# 127.0.0.1 (the SSE row is time to the first event, not the whole stream).
#
# Needs gleam, erl/erlc (OTP 27+), curl (to wait for the server), and the control-plane Postgres from
# docker-compose.yml. Uses the database BENCH_DB (default gooey_bench), whose
# observe tables are truncated and re-seeded on every run.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
GUEST="$ROOT/priv/guest_agent"
BENCH_DB="${BENCH_DB:-gooey_bench}"
PG_URL="${BENCH_PG_URL:-postgres://gooey:gooey@localhost:5433}"
DB_URL="$PG_URL/$BENCH_DB"
PG_CONTAINER="${BENCH_PG_CONTAINER:-control-plane-postgres-1}"
VMS="${BENCH_VMS:-50}"
PORT="${BENCH_PORT:-4700}"
REQUESTS="${BENCH_REQUESTS:-200}"
WARMUP=20
TICKS=120960 # 7 days at 5 s
WORK="$(mktemp -d)"
BASE="http://127.0.0.1:$PORT"

# Git Bash paths are not Windows paths; erl and psql get the native form.
to_native() {
  if command -v cygpath >/dev/null 2>&1; then cygpath -m "$1"; else printf '%s' "$1"; fi
}

psql_run() {
  docker exec -i "$PG_CONTAINER" psql -X -q -v ON_ERROR_STOP=1 -U gooey "$@"
}

SERVER=""
cleanup() {
  if [ -n "$SERVER" ] && kill -0 "$SERVER" 2>/dev/null; then
    touch "$WORK/stop"
    wait "$SERVER" || true
  fi
  rm -rf "$WORK"
}
trap cleanup EXIT

echo "== build"
(cd "$ROOT" && gleam build >/dev/null)

echo "== database $BENCH_DB"
if [ "$(psql_run -d postgres -tAc "select 1 from pg_database where datname = '$BENCH_DB'")" != "1" ]; then
  psql_run -d postgres -c "create database $BENCH_DB"
fi
(cd "$ROOT" && DATABASE_URL="$DB_URL" gleam run -m cigogne all)

echo "== compile bench helpers"
WORK_N="$(to_native "$WORK")"
erlc -o "$WORK_N" "$(to_native "$GUEST/gooey_observe.erl")" \
  "$(to_native "$HERE/bench_observe_query_serve.erl")"
BEAM_ARGS=(-pa "$WORK_N")
for dir in "$ROOT"/build/dev/erlang/*/ebin; do
  BEAM_ARGS+=(-pa "$(to_native "$dir")")
done

echo "== snapshot body from the sampler"
erl -noshell "${BEAM_ARGS[@]}" -eval \
  "try bench_observe_query_serve:template(\"$WORK_N/body.json\") of _ -> halt(0) catch _:E:S -> io:format(standard_error, \"~p~n\", [{E, S}]), halt(1) end."
BODY_BYTES="$(wc -c < "$WORK/body.json" | tr -d ' ')"
echo "body: $BODY_BYTES bytes"

echo "== seed $VMS VMs: 7 days of samples, last hour of snapshots"
{
  cat <<SQL
begin;
truncate observe_samples, observe_snapshots, observe_rollups;

insert into observe_samples (
  vm_id, boot_ms, seq, taken_at,
  memory_total, memory_processes, memory_binary, memory_ets,
  process_count, run_queue, port_count, reductions_delta,
  max_message_queue_len, scan_us, interval_ms_effective,
  dropped_total, skipped_ticks_total
)
select
  'vm-' || lpad(v::text, 3, '0'), 1, t,
  (now() at time zone 'utc') - make_interval(secs => ($TICKS - t) * 5),
  40000000 + (t * 7919 + v * 104729) % 20000000,
  20000000 + (t * 7919 + v * 104729) % 10000000,
  5000000 + (t * 31) % 2000000,
  2000000 + (t * 17) % 1000000,
  150 + (t * 13 + v) % 50,
  (t + v) % 3,
  12 + v % 5,
  1000000 + (t * 97 + v * 11) % 500000,
  (t + v) % 40,
  300 + (t * 7 + v) % 400,
  5000,
  0,
  0
from generate_series(1, $TICKS) as t
cross join generate_series(1, $VMS) as v
-- Time-major, the order the collector writes in: one VM's rows are spread
-- over the table, not packed together (which would flatter the queries).
order by t, v;

-- The rollups as observe_store.sql builds them, also time-major.
insert into observe_rollups
select
  vm_id, p.period_ms,
  date_bin(p.period_ms * interval '1 millisecond', taken_at, timestamp 'epoch') as bucket,
  count(*),
  coalesce(sum(memory_total), 0), count(memory_total), max(memory_total),
  coalesce(sum(memory_processes), 0), count(memory_processes), max(memory_processes),
  coalesce(sum(memory_binary), 0), count(memory_binary), max(memory_binary),
  coalesce(sum(memory_ets), 0), count(memory_ets), max(memory_ets),
  coalesce(sum(process_count), 0), count(process_count), max(process_count),
  coalesce(sum(run_queue), 0), count(run_queue), max(run_queue),
  coalesce(sum(port_count), 0), count(port_count), max(port_count),
  coalesce(sum(reductions_delta), 0), count(reductions_delta), max(reductions_delta),
  coalesce(sum(max_message_queue_len), 0), count(max_message_queue_len), max(max_message_queue_len),
  coalesce(sum(scan_us), 0), count(scan_us), max(scan_us),
  coalesce(sum(interval_ms_effective), 0), count(interval_ms_effective), max(interval_ms_effective),
  coalesce(sum(dropped_total), 0), count(dropped_total), max(dropped_total),
  coalesce(sum(skipped_ticks_total), 0), count(skipped_ticks_total), max(skipped_ticks_total)
from observe_samples
cross join (values (60000::bigint), (600000::bigint), (3600000::bigint)) as p(period_ms)
group by 1, 2, 3
order by 3, 2, 1;

create temp table tpl (body jsonb);
insert into tpl (body) values (\$tpl\$
SQL
  cat "$WORK/body.json"
  cat <<SQL
\$tpl\$::jsonb);

insert into observe_snapshots (vm_id, boot_ms, seq, taken_at, body)
select
  'vm-' || lpad(v::text, 3, '0'), 1, t,
  taken.taken_at,
  tpl.body || jsonb_build_object(
    'seq', t,
    'boot_ms', 1,
    'taken_at_ms', floor(extract(epoch from taken.taken_at) * 1000)::bigint)
from generate_series(1, $VMS) as v
cross join generate_series($((TICKS - 719)), $TICKS) as t
cross join tpl
cross join lateral (
  select (now() at time zone 'utc') - make_interval(secs => ($TICKS - t) * 5) as taken_at
) as taken;

commit;
-- What autovacuum does continuously for the collector's trickle of inserts,
-- done once for this bulk load, so the run measures the steady state rather
-- than racing autovacuum through 6 million fresh rows (until it has run,
-- index-only scans still visit the heap).
vacuum (analyze) observe_samples;
vacuum (analyze) observe_snapshots;
vacuum (analyze) observe_rollups;
-- And the load's gigabytes of WAL flushed now, not by checkpoints that would
-- otherwise run through the measurements.
checkpoint;
SQL
} > "$WORK/seed.sql"
psql_run -d "$BENCH_DB" < "$WORK/seed.sql"
psql_run -d "$BENCH_DB" -c "select 'observe_samples' as table_name, count(*) as rows, pg_size_pretty(pg_total_relation_size('observe_samples')) as size from observe_samples union all select 'observe_snapshots', count(*), pg_size_pretty(pg_total_relation_size('observe_snapshots')) from observe_snapshots union all select 'observe_rollups', count(*), pg_size_pretty(pg_total_relation_size('observe_rollups')) from observe_rollups"

echo "== start query API on 127.0.0.1:$PORT"
DATABASE_URL="$DB_URL" BENCH_PORT="$PORT" BENCH_STOP_FILE="$(to_native "$WORK/stop")" \
  erl -noshell "${BEAM_ARGS[@]}" -eval \
  'try bench_observe_query_serve:main() catch _:E:S -> io:format(standard_error, "~p~n", [{E, S}]), halt(1) end.' \
  > "$WORK/server.log" 2>&1 &
SERVER=$!
ready=""
for _ in $(seq 1 120); do
  if curl -s -o /dev/null "$BASE/observe/vms"; then ready=1; break; fi
  if ! kill -0 "$SERVER" 2>/dev/null; then cat "$WORK/server.log" >&2; exit 1; fi
  sleep 1
done
if [ -z "$ready" ]; then cat "$WORK/server.log" >&2; echo "query API did not answer" >&2; exit 1; fi

# Request times are relative to now, so the windows always hold seeded data.
NOW="$(date +%s%3N)"

# Prints one table row: count, non-200 responses, p50, p95, p99, max (ms).
summarize() {
  local label="$1" conc="$2" file="$3" n bad
  n="$(wc -l < "$file" | tr -d ' ')"
  bad="$(awk '$2 != "200"' "$file" | wc -l | tr -d ' ')"
  awk '{ printf "%.1f\n", $3 * 1000 }' "$file" | sort -n > "$file.ms"
  pct() {
    awk -v p="$1" '{ a[NR] = $1 } END {
      i = int(NR * p + 0.999); if (i < 1) i = 1; if (i > NR) i = NR; print a[i] }' "$file.ms"
  }
  printf '%-15s %4s %5s %5s %9s %9s %9s %9s\n' "$label" "$conc" "$n" "$bad" \
    "$(pct 0.5)" "$(pct 0.95)" "$(pct 0.99)" "$(tail -n 1 "$file.ms")"
}

# One row of the table, measured by the Erlang load client
# (bench_observe_query_serve): http_get or sse, then its environment. A warm-up
# of WARMUP requests first, then REQUESTS at concurrency 1 and at 10.
bench() {
  local name="$1" fun="$2" conc
  shift 2
  for conc in 0 1 10; do
    env "$@" BENCH_NAME="$name" BENCH_PORT="$PORT" BENCH_VMS="$VMS" \
      BENCH_REQUESTS="$([ "$conc" = 0 ] && echo "$WARMUP" || echo "$REQUESTS")" \
      BENCH_CONC="$((conc > 0 ? conc : 1))" \
      erl -noshell "${BEAM_ARGS[@]}" -eval \
      "try bench_observe_query_serve:$fun() of _ -> halt(0) catch _:E:S -> io:format(standard_error, \"~p~n\", [{E, S}]), halt(1) end." \
      > "$WORK/$name-$conc.txt"
    [ "$conc" = 0 ] || summarize "$name" "$conc" "$WORK/$name-$conc.txt"
  done
}

echo
echo "== latency, ${VMS} VMs, $REQUESTS requests per row (ms)"
printf '%-15s %4s %5s %5s %9s %9s %9s %9s\n' endpoint conc n bad p50 p95 p99 max
bench fleet http_get BENCH_PATH="observe/vms?window_ms=900000"
bench series_1h http_get BENCH_PATH="observe/vms/{vm}/series?from=$((NOW - 3600000))&to=$NOW"
bench series_24h http_get BENCH_PATH="observe/vms/{vm}/series?from=$((NOW - 86400000))&to=$NOW"
bench series_7d http_get BENCH_PATH="observe/vms/{vm}/series?from=$((NOW - 604700000))&to=$NOW"
bench latest http_get BENCH_PATH="observe/vms/{vm}/latest"
bench snapshots_50 http_get BENCH_PATH="observe/vms/{vm}/snapshots?limit=50"
# The event stream, for a client resuming 60 snapshots back: time to the
# first whole event.
bench sse_first_event sse BENCH_LAST_ID="1.$((TICKS - 60))"

echo
echo "snapshot body: $BODY_BYTES bytes"
