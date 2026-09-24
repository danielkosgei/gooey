-- Records one instance's attempt within a hot rollout.
insert into hot_upgrade_attempts (instance_id, from_release_id, to_release_id, hot_deploy_id)
values ($1, $2, $3, $4)
returning id, instance_id, from_release_id, to_release_id, status, detail, created_at, updated_at;
