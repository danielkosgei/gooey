select id, placement_id, node_id, release_id, status, started_at
from instances
where id = $1;
