--- migration:up

-- Per-node distributed-Erlang cookie, not a single global one: a leaked
-- cookie only exposes that one node's connection, not the whole fleet's.
-- See control-plane/docs/clustering.md.
alter table nodes add column dist_cookie text not null;

--- migration:down

alter table nodes drop column dist_cookie;

--- migration:end
