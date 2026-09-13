-- The one Placement (if any) an app has in a given region - looked up
-- before a cold deploy decides whether it's creating a placement's
-- first instances or replacing an already-running release.
select id, app_id, region_id, desired_release_id, desired_replica_count, created_at, updated_at
from placements
where app_id = $1 and region_id = $2;
