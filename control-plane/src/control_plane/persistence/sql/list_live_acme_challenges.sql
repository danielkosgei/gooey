-- Challenges still being validated, for an edge node that just subscribed.
select token, key_authorization, domain, expires_at
from acme_challenges
where expires_at > (now() at time zone 'utc');
