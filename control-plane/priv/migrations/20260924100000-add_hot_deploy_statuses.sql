--- migration:up

-- Automatic rollback (docs/hot-upgrade-deploy.md, "Automatic rollback"):
-- a hot deploy and each of its per-instance attempts move through
-- upgrading -> soaking -> permanent (committed) | rolling_back ->
-- rolled_back | rollback_failed, every step persisted so a control-plane
-- restart mid-rollout picks up where it left off. `permanent`,
-- `rolled_back` and `errored` already exist. Added in a migration of
-- their own: Postgres won't use a new enum value in the transaction that
-- adds it, and the next migration's index does.
alter type hot_upgrade_status add value 'upgrading';
alter type hot_upgrade_status add value 'soaking';
alter type hot_upgrade_status add value 'rolling_back';
alter type hot_upgrade_status add value 'rollback_failed';

--- migration:down

-- Postgres can't drop enum values; they stay, unused.
select 1;

--- migration:end
