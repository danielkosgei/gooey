-- Register a node and return the full row.
insert into nodes (region_id, hostname, erlang_node_name, mesh_public_key, mesh_ip, agent_version, cpu_millicores, memory_mb, dist_cookie)
values ($1, $2, $3, $4, $5, $6, $7, $8, $9)
returning id, region_id, hostname, erlang_node_name, mesh_public_key, mesh_ip, agent_version, cpu_millicores, memory_mb, health_status, last_heartbeat_at, decommissioned_at, created_at, dist_cookie;
