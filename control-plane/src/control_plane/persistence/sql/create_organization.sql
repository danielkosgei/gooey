-- Create an organization and return the full row.
insert into organizations (name, owner_user_id)
values ($1, $2)
returning id, name, owner_user_id, created_at;
