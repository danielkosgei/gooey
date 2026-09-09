-- Update a node's health status and heartbeat timestamp.
update nodes
set health_status = $2, last_heartbeat_at = (now() at time zone 'utc')
where id = $1
returning id, region_id, hostname, erlang_node_name, mesh_public_key, mesh_ip, agent_version, cpu_millicores, memory_mb, health_status, last_heartbeat_at, decommissioned_at, created_at, dist_cookie, wg_listen_port;
