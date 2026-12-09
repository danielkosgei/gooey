-- Deletes the samples taken before `$1` (unix ms): the retention horizon.
delete from observe_samples
where taken_at < timestamp 'epoch' + $1::bigint * interval '1 millisecond';
