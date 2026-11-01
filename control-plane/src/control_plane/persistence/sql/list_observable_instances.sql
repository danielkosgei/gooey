-- The instances whose runtime health is worth sampling: every one that is
-- running or draining (a starting one has no BEAM to ask yet), with the node
-- it runs on and that node's mesh address - where its node-agent listens.
-- Nodes that are unreachable are left out: asking them would only time out.
select i.id as instance_id, i.node_id, n.mesh_ip
from instances i
join nodes n on n.id = i.node_id
where i.status in ('running', 'draining')
  and n.health_status <> 'unreachable'
  and n.decommissioned_at is null
order by i.started_at, i.id;
