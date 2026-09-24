-- Rollouts a control-plane restart left mid-way, to resume.
select id, placement_id, from_release_id, to_release_id, release_app, from_vsn, to_vsn, package_source, package_sha256, status, reason, created_at, updated_at
from hot_deploys
where status in ('upgrading', 'soaking', 'rolling_back')
order by created_at asc;
