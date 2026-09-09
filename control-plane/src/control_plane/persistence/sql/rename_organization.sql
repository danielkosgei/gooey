-- Rename an organization and return the updated row.
update organizations
set name = $2
where id = $1
returning id, name, owner_user_id, created_at;
