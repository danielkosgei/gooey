-- Starts a hot rollout at 'upgrading'. Fails on the partial unique index
-- if the placement already has an active one - the deploy lock.
insert into hot_deploys
  (placement_id, from_release_id, to_release_id, release_app, from_vsn, to_vsn, package_source, package_sha256)
values ($1, $2, $3, $4, $5, $6, $7, $8)
returning id, placement_id, from_release_id, to_release_id, release_app, from_vsn, to_vsn, package_source, package_sha256, status, reason, created_at, updated_at;
