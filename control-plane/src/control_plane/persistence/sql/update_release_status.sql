-- Update a release's build-lifecycle status (pending/building/built/failed).
-- Deliberately not "is this running anywhere" - that's Placement/Instance's
-- job, see docs/data-model.md §2.6.
update releases
set status = $2
where id = $1
returning id, app_id, version, artifact_ref, strategy, status, previous_release_id, created_by, created_at, build_log_ref;
