-- The newest snapshot body of one VM as JSON text, if it has one.
select body::text as body
from observe_snapshots
where vm_id = $1
order by boot_ms desc, seq desc
limit 1;
