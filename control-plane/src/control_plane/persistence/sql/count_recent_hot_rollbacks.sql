-- Rollouts of this placement that ended rolled back (or failing to roll
-- back) within the last $2 seconds - the cooldown before another one.
select count(*) as rollbacks
from hot_deploys
where placement_id = $1
  and status in ('rolled_back', 'rollback_failed')
  and updated_at > (now() at time zone 'utc') - make_interval(secs => $2);
