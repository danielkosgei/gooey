-- Fetch a single release by id.
select id, app_id, version, artifact_ref, strategy, status, previous_release_id, created_by, created_at, build_log_ref
from releases
where id = $1;
