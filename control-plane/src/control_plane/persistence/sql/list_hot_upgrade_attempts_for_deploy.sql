-- One rollout's per-instance attempts, in the order they started.
select id, instance_id, from_release_id, to_release_id, status, detail, created_at, updated_at
from hot_upgrade_attempts
where hot_deploy_id = $1
order by created_at asc, id asc;
