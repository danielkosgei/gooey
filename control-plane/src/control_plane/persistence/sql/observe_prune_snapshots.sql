-- Deletes the snapshot bodies taken before `$1` (unix ms): the retention
-- horizon for bodies, which is shorter than for samples.
delete from observe_snapshots
where taken_at < timestamp 'epoch' + $1::bigint * interval '1 millisecond';
