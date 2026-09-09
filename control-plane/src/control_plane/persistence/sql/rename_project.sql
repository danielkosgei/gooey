-- Rename a project and return the updated row.
update projects
set name = $2
where id = $1
returning id, org_id, name, created_at;
