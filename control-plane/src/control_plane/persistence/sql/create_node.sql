-- Register a node and return the full row. `id` and `mesh_ip` are
-- supplied by the caller rather than defaulted in SQL: the overlay IP is
-- deterministically derived from the node's id and its region's
-- region_index (see control_plane/wireguard.gleam), so the id has to be
-- chosen before the row exists in order to compute it.
insert into nodes (id, region_id, hostname, erlang_node_name, mesh_public_key, mesh_ip, agent_version, cpu_millicores, memory_mb, dist_cookie, wg_listen_port)
values ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11)
returning id, region_id, hostname, erlang_node_name, mesh_public_key, mesh_ip, agent_version, cpu_millicores, memory_mb, health_status, last_heartbeat_at, decommissioned_at, created_at, dist_cookie, wg_listen_port;
