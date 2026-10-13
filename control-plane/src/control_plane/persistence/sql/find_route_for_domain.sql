-- Minimal forwarding (until edge routing exists): one running instance of
-- the app a domain is attached to, with the node it runs on.
select d.target_port, i.id as instance_id, n.id as node_id, n.mesh_ip
from domains d
join placements p on p.app_id = d.app_id
join instances i on i.placement_id = p.id
join nodes n on n.id = i.node_id
where d.domain = $1 and i.status = 'running'
order by i.started_at desc
limit 1;
