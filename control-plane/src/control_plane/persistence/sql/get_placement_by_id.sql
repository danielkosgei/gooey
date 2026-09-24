-- One Placement by id - how a resumed hot rollout finds the placement it
-- belongs to.
select id, app_id, region_id, desired_release_id, desired_replica_count, created_at, updated_at
from placements
where id = $1;
