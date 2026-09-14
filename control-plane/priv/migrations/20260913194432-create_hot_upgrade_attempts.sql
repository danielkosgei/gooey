--- migration:up

-- Per-instance hot-upgrade attempt tracking - the task brief's own
-- "pending -> installed -> permanent -> failed" state machine (see
-- control_plane/hot_upgrade.gleam). One row per instance per attempt
-- (not one row per instance, updated in place): a failed attempt
-- followed by a cold-deploy fallback, or a retried hot upgrade, both
-- want their own history rather than overwriting what happened before -
-- the same "keep the attempt, not just the current state" reasoning
-- `releases` already uses for `previous_release_id` chains rather than
-- mutating a release row in place.
--
-- The enum values are 'queued'/'errored', not 'pending'/'failed':
-- squirrel (this project's typed-SQL generator) turns every Postgres
-- enum into a Gleam custom type with PascalCase variant names and no
-- per-enum namespacing, so a second enum sharing either value would
-- collide with `release_status`'s already-generated bare `Pending`/
-- `Failed` constructors in the same `sql.gleam` module - the exact
-- problem migration 20260913170630 already hit and fixed the same way
-- for `instance_status.failed`. `persistence/hot_upgrade_attempts.gleam`'s
-- own `AttemptStatus` type still calls these `Pending`/`Failed` at the
-- application level, independent of the column's on-disk label.
--
-- Named `hot_upgrade_status`, not `hot_upgrade_attempt_status`: the
-- longer name pushes squirrel's own generated
-- `hot_upgrade_attempt_status_decoder() -> decode.Decoder(HotUpgradeAttemptStatus)`
-- signature past `gleam format`'s line-length limit, and squirrel's own
-- raw output is what `gleam run -m squirrel check` (run in CI) demands
-- byte-for-byte - `gleam format` wrapping it afterward makes that check
-- fail instead. Found for real via a failed CI run, not guessed.
create type hot_upgrade_status as enum ('queued', 'installed', 'permanent', 'errored');

create table hot_upgrade_attempts (
  id uuid primary key default gen_random_uuid(),
  instance_id uuid not null references instances (id) on delete cascade,
  from_release_id uuid not null references releases (id),
  to_release_id uuid not null references releases (id),
  status hot_upgrade_status not null default 'queued',
  detail text,
  created_at timestamp not null default (now() at time zone 'utc'),
  updated_at timestamp not null default (now() at time zone 'utc')
);

create index hot_upgrade_attempts_instance_id_idx on hot_upgrade_attempts (instance_id);

--- migration:down

drop table hot_upgrade_attempts;
drop type hot_upgrade_status;

--- migration:end
