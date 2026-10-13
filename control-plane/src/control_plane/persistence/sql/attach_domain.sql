-- Attaches a domain (already normalised) to an app, or records the
-- platform wildcard. Starts at 'awaiting_dns'; the issuer takes it from
-- there.
insert into domains (domain, app_id, kind, target_port)
values ($1, $2, $3, $4)
returning domain, app_id, kind, target_port, status, cert_chain_pem, cert_key_sealed, not_before, not_after, renew_after, last_error, failures, next_attempt_at, lease_owner, lease_until;
