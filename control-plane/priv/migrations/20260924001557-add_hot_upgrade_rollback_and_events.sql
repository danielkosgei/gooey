--- migration:up

-- Connection-draining safeguards (see docs/hot-upgrade-deploy.md): an
-- upgrade can now end *rolled back* - installed, failed its post-upgrade
-- health gate, and the previous release was restored - which is neither
-- `permanent` nor a plain failure (the node is healthy and on the old
-- release). Named `rolled_back` (no squirrel constructor collides with
-- it, unlike `pending`/`failed` - see the create_hot_upgrade_attempts
-- migration's own comment).
alter type hot_upgrade_status add value 'rolled_back';

-- The step-by-step record of an attempt: every phase the guest agent
-- reported (pre-flight, suspend, install, migrate, health window,
-- rollback ...), in order, each with its own detail text (timings ride
-- along there) - what the CLI/UI shows to explain *why* an attempt ended
-- the way it did. `seq` orders events within an attempt (event
-- timestamps alone can tie).
create table hot_upgrade_events (
  id uuid primary key default gen_random_uuid(),
  attempt_id uuid not null references hot_upgrade_attempts (id) on delete cascade,
  seq int not null,
  phase text not null,
  detail text not null default '',
  created_at timestamp not null default (now() at time zone 'utc'),
  constraint hot_upgrade_events_attempt_seq_key unique (attempt_id, seq)
);

--- migration:down

-- Postgres can't drop a single enum value, so `rolled_back` stays in
-- `hot_upgrade_status` on a down migration - harmless (nothing reads it
-- once this table's callers are gone), and recreating the enum would
-- mean rewriting `hot_upgrade_attempts.status` for no benefit.
drop table hot_upgrade_events;

--- migration:end
