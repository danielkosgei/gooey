-- Repoints a running instance at the release it's actually running -
-- called once a hot upgrade reaches 'permanent': unlike a cold deploy
-- (a brand-new `Instance` row per release), a hot upgrade keeps the
-- same instance/pid/process alive and just changes what code it's
-- running, so this is the only place `instances.release_id` is ever
-- updated in place rather than being fixed at `create_instance` time.
update instances
set release_id = $2
where id = $1
returning id, placement_id, node_id, release_id, status, started_at;
