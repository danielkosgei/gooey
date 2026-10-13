select domain, app_id, kind, target_port, status, cert_chain_pem, cert_key_sealed, not_before, not_after, renew_after, last_error, failures, next_attempt_at, lease_owner, lease_until
from domains
where domain = $1;
