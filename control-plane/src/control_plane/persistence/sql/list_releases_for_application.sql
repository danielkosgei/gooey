-- List all releases for an application, newest version first - this is
-- the chain that rollback/diffing walk (see docs/data-model.md §1b).
select id, app_id, version, artifact_ref, strategy, status, previous_release_id, created_by, created_at, build_log_ref
from releases
where app_id = $1
order by version desc;
