-- Every instance ever created under a placement, newest first - what
-- a cold deploy's cutover step scans to find previously-`running`
-- instances to drain once the new one takes over.
select id, placement_id, node_id, release_id, status, started_at
from instances
where placement_id = $1
order by started_at desc;
