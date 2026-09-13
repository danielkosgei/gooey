-- Create an application's first release (no predecessor). A separate
-- query from create_release.sql because Postgres doesn't expose parameter
-- nullability to squirrel, so a nullable previous_release_id can't be a
-- plain query parameter - see squirrel's README FAQ on nullable params.
insert into releases (app_id, version, artifact_ref, strategy, created_by)
values ($1, $2, $3, $4, $5)
returning id, app_id, version, artifact_ref, strategy, status, previous_release_id, created_by, created_at, build_log_ref;
