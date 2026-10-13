-- The hosts the edge routes: every custom domain attached to an app, with the
-- port the app listens on (the platform wildcard has no app and no route).
select domain, app_id, target_port
from domains
where kind = 'custom' and app_id is not null
order by domain;
