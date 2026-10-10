-- Earlier rollouts of this placement to this release that rolled back:
-- a release that failed once isn't retried automatically.
select count(*) as failures
from hot_deploys
where placement_id = $1
  and to_release_id = $2
  and status in ('rolled_back', 'rollback_failed');
