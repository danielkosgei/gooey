-- The instances the edge may route to or must keep track of: every instance
-- that is starting, running or draining, of an app that has a domain, with
-- the node it runs on (and that node's health) and the version of the release
-- it runs. Oldest first,
-- so the order of an app's targets is stable.
select p.app_id, i.id as instance_id, i.node_id, n.mesh_ip, i.status,
       r.version as release_version, n.health_status as node_health,
       n.decommissioned_at as node_decommissioned_at
from instances i
join placements p on p.id = i.placement_id
join nodes n on n.id = i.node_id
join releases r on r.id = i.release_id
where i.status in ('starting', 'running', 'draining')
  and p.app_id in (
    select app_id from domains where kind = 'custom' and app_id is not null
  )
order by i.started_at, i.id;
