-- Every attached domain, for the renewal scheduler to pick from.
select domain, app_id, kind, target_port, status, cert_chain_pem, cert_key_sealed, not_before, not_after, renew_after, last_error, failures, next_attempt_at, lease_owner, lease_until
from domains
order by domain;
