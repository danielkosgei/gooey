-- Creates an app's placement for a region, or updates its desired
-- state if one already exists (the `placements_app_id_region_id_key`
-- unique constraint - see docs/data-model.md §2.7: "an app can have
-- many Placements, one per region it runs in"). A cold deploy of a
-- brand-new app creates the row; a cold deploy of a new release for an
-- app already running in this region just updates desired_release_id/
-- desired_replica_count in place, matching §1a's own workflow ("set
-- Placement.desired_release_id" - not create a second Placement row).
insert into placements (app_id, region_id, desired_release_id, desired_replica_count)
values ($1, $2, $3, $4)
on conflict (app_id, region_id) do update
  set desired_release_id = excluded.desired_release_id,
      desired_replica_count = excluded.desired_replica_count,
      updated_at = (now() at time zone 'utc')
returning id, app_id, region_id, desired_release_id, desired_replica_count, created_at, updated_at;
