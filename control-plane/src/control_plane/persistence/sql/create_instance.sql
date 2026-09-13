-- Records a new instance about to be provisioned - always created at
-- 'starting' (the column's own default), before the node agent has
-- even been asked to boot it, so a crash between "chose a node" and
-- "node agent confirmed the VM is up" still leaves a real, queryable
-- row rather than losing track of the attempt entirely.
insert into instances (placement_id, node_id, release_id)
values ($1, $2, $3)
returning id, placement_id, node_id, release_id, status, started_at;
