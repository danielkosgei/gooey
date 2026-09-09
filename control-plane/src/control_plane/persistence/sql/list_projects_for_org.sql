-- List all projects belonging to an organization.
select id, org_id, name, created_at
from projects
where org_id = $1
order by created_at desc;
