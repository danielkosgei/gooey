--- migration:up

-- squirrel (this project's typed-SQL generator) turns every Postgres
-- enum into a Gleam custom type with PascalCase variant names, with no
-- per-enum namespacing - two different enums sharing a variant name
-- generate two colliding bare Gleam constructors in the same module
-- (a real "gleam build" failure, not a guess - see
-- control_plane/persistence/instances.gleam's own doc comment, the
-- first caller to actually decode `instance_status`, which is what
-- surfaced this). `release_status` already has a `failed` value,
-- already used throughout the build-orchestration pipeline - renaming
-- that one instead would touch far more already-shipped code for no
-- benefit. `instance_status.failed` is renamed to `crashed` here,
-- before this brand-new enum value has any real rows depending on its
-- exact spelling - `persistence/instances.gleam`'s own `InstanceStatus`
-- Gleam type still calls this `Failed` at the application level (that
-- mapping is this project's own choice, independent of the column's
-- on-disk enum label).
alter type instance_status rename value 'failed' to 'crashed';

--- migration:down

alter type instance_status rename value 'crashed' to 'failed';

--- migration:end
