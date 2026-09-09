-- Create a region and return the full row, including the region_index
-- WireGuard overlay-IP assignment partitions on (see docs/wireguard-mesh.md).
insert into regions (name, provider)
values ($1, $2)
returning id, name, provider, region_index;
