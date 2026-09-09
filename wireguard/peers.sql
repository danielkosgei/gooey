-- Every other active node's WireGuard mesh identity, for building this
-- node's peer list. :self_id excludes the node fetching its own list.
--
-- Prototype for wireguard/reconcile.sh: talks to Postgres directly
-- because neither a real control-plane API nor the node agent exist yet
-- (see docs/wireguard-mesh.md and this repo's control-plane/docs/). A
-- real distribution channel would replace *how* this data is fetched,
-- not the shape of what a peer config needs.
select hostname, mesh_public_key, mesh_ip, wg_listen_port
from nodes
where decommissioned_at is null
  and id != :'self_id';
