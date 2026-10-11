-- Records the platform wildcard (`*.<platform domain>`): no app - every
-- app's `<name>.<platform domain>` is served from its one certificate,
-- obtained with DNS-01.
insert into domains (domain, kind, target_port)
values ($1, 'platform_wildcard', 0)
on conflict (domain) do nothing
returning domain, app_id, kind, target_port, status, cert_chain_pem, cert_key_sealed, not_before, not_after, renew_after, last_error, failures, next_attempt_at, lease_owner, lease_until;
