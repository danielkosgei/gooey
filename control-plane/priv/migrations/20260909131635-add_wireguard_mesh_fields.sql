--- migration:up

-- Deterministic overlay-IP partitioning needs a small, stable per-region
-- number (see docs/wireguard-mesh.md) - a region's uuid isn't a compact
-- address-space slot to build a /24 out of. Identity, not a manual
-- sequence: auto-created and auto-dropped with the column.
alter table regions add column region_index int generated always as identity;

alter table nodes add column wg_listen_port int not null default 51820;

--- migration:down

alter table nodes drop column wg_listen_port;
alter table regions drop column region_index;

--- migration:end
