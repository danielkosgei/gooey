-- Fleet-wide active (starting or running - anything actually consuming
-- a node's capacity right now) instance counts, grouped by node - one
-- query for the whole fleet rather than one per node, since this is
-- what resyncs the scheduler's capacity view before every placement
-- decision (see control_plane/deploy.gleam). A node with zero active
-- instances doesn't appear in the result at all - the caller treats a
-- missing node_id as a count of zero.
select node_id, count(*) as active_count
from instances
where status in ('starting', 'running')
group by node_id;
