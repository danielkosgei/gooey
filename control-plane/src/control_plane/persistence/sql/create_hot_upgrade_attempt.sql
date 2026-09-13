-- Records a hot-upgrade attempt for one instance, always starting at
-- 'pending' (the table's own column default) - before node-agent is
-- even asked to relay the package, matching `create_instance.sql`'s
-- own "the row exists before the remote call" precedent.
insert into hot_upgrade_attempts (instance_id, from_release_id, to_release_id)
values ($1, $2, $3)
returning id, instance_id, from_release_id, to_release_id, status, detail, created_at, updated_at;
