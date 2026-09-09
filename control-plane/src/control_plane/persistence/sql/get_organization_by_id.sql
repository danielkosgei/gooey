-- Fetch a single organization by id.
select id, name, owner_user_id, created_at
from organizations
where id = $1;
