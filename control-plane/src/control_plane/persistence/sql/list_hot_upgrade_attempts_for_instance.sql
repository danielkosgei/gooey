-- Every hot-upgrade attempt ever recorded for one instance, most
-- recent first - a failed attempt followed by a retry (or a cold-
-- deploy fallback) both leave their own row rather than overwriting
-- what happened before (see the migration's own comment).
select id, instance_id, from_release_id, to_release_id, status, detail, created_at, updated_at
from hot_upgrade_attempts
where instance_id = $1
order by created_at desc;
