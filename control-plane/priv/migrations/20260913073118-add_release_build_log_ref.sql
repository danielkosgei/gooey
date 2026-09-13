--- migration:up

-- Nullable: a release created before its build finishes (status
-- pending/building) has no log yet, and older rows predating this
-- column have none either. `artifact_ref` stays required (not null) -
-- the build-orchestration task creates a release row with a
-- placeholder artifact_ref (its final, content-hash-derived value
-- isn't known until the build output exists to hash) rather than
-- relaxing that constraint, so a null/empty artifact_ref is never a
-- valid state to model.
alter table releases add column build_log_ref text;

--- migration:down

alter table releases drop column build_log_ref;

--- migration:end