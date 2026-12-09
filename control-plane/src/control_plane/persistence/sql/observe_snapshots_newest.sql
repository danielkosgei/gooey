-- The newest `$2` snapshots of one VM, newest first, with their bodies as JSON
-- text (passed on to the reader untouched).
select boot_ms, seq, body::text as body
from observe_snapshots
where vm_id = $1
order by boot_ms desc, seq desc
limit $2;
