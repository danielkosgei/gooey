-- Deletes the rollups of periods that began before `$1` (unix ms): the same
-- horizon as the samples they summarise.
delete from observe_rollups
where bucket < timestamp 'epoch' + $1::bigint * interval '1 millisecond';
