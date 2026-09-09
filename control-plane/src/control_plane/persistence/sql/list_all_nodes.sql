-- List every registered node, regardless of region. Used by the
-- clustering subsystem to reconcile its connections against the full
-- fleet on boot (see control-plane/docs/clustering.md).
select id, region_id, hostname, erlang_node_name, mesh_public_key, mesh_ip, agent_version, cpu_millicores, memory_mb, health_status, last_heartbeat_at, decommissioned_at, created_at, dist_cookie, wg_listen_port
from nodes
where decommissioned_at is null
order by created_at desc;
