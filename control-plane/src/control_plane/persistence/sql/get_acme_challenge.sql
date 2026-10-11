select token, key_authorization, domain, expires_at
from acme_challenges
where token = $1 and expires_at > (now() at time zone 'utc');
