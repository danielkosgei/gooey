--- migration:up

-- One row per hot rollout of a placement to a new release (the
-- per-instance steps stay in `hot_upgrade_attempts`, now linked here).
-- Carries what's needed to resume the rollout after a control-plane
-- restart: the package every instance gets, and the versions involved.
create table hot_deploys (
  id uuid primary key default gen_random_uuid(),
  placement_id uuid not null references placements (id) on delete cascade,
  from_release_id uuid not null references releases (id),
  to_release_id uuid not null references releases (id),
  release_app text not null,
  from_vsn text not null,
  to_vsn text not null,
  package_source text not null,
  package_sha256 text not null,
  status hot_upgrade_status not null default 'upgrading',
  reason text,
  created_at timestamp not null default (now() at time zone 'utc'),
  updated_at timestamp not null default (now() at time zone 'utc')
);

-- The deploy lock: at most one active rollout per placement - two quick
-- upgrade/rollback cycles on the same processes can leave them on code
-- that the next load purges.
create unique index hot_deploys_one_active_per_placement
  on hot_deploys (placement_id)
  where status in ('upgrading', 'soaking', 'rolling_back');

alter table hot_upgrade_attempts
  add column hot_deploy_id uuid references hot_deploys (id) on delete cascade;

--- migration:down

alter table hot_upgrade_attempts drop column hot_deploy_id;
drop table hot_deploys;

--- migration:end
