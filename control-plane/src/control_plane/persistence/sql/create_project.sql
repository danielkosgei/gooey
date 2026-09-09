-- Create a project inside an organization and return the full row.
insert into projects (org_id, name)
values ($1, $2)
returning id, org_id, name, created_at;
