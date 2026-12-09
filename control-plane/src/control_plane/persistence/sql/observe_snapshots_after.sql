-- One VM's snapshots after the cursor `(boot_ms, seq)`, oldest first, at most
-- `$4`. A cursor from an earlier boot sorts before the rest of this boot, so
-- it comes back as "everything after it", as it should.
select boot_ms, seq, body::text as body
from observe_snapshots
where vm_id = $1
  and (boot_ms, seq) > ($2, $3)
order by boot_ms, seq
limit $4;
