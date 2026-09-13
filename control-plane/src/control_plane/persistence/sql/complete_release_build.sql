-- Record the outcome of a build for a release created with a
-- placeholder artifact_ref (see releases.gleam's create_pending):
-- the real, content-hash-derived artifact_ref on success, or a
-- storage location for the compile logs either way, plus the final
-- status (built/failed).
update releases
set artifact_ref = $2, status = $3, build_log_ref = $4
where id = $1
returning id, app_id, version, artifact_ref, strategy, status, previous_release_id, created_by, created_at, build_log_ref;
