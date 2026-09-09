-- List all organizations, most recently created first.
select id, name, owner_user_id, created_at
from organizations
order by created_at desc;
