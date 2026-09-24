-- Moves a hot rollout to its next state (see the create_hot_deploys
-- migration), with the reason when it ends anywhere but committed.
update hot_deploys
set status = $2, reason = $3, updated_at = (now() at time zone 'utc')
where id = $1
returning id, placement_id, from_release_id, to_release_id, release_app, from_vsn, to_vsn, package_source, package_sha256, status, reason, created_at, updated_at;
