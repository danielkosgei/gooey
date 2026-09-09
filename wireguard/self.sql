-- This node's own mesh_ip and wg_listen_port, for the [Interface]
-- section wireguard/reconcile.sh builds. See docs/wireguard-mesh.md.
select mesh_ip, wg_listen_port
from nodes
where id = :'self_id' and decommissioned_at is null;
