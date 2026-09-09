-- Fetch a single project by id.
select id, org_id, name, created_at
from projects
where id = $1;
