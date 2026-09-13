-- Transitions one instance's lifecycle status - starting -> running on
-- a successful health check, starting -> failed on a failed one,
-- running -> draining on cutover to a newer instance, draining/failed
-- -> stopped once actually deprovisioned.
update instances
set status = $2
where id = $1
returning id, placement_id, node_id, release_id, status, started_at;
