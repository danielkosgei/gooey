-- Create a release that chains off an existing one. See
-- create_first_release.sql for why this is a separate query.
insert into releases (app_id, version, artifact_ref, strategy, previous_release_id, created_by)
values ($1, $2, $3, $4, $5, $6)
returning id, app_id, version, artifact_ref, strategy, status, previous_release_id, created_by, created_at, build_log_ref;
