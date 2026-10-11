-- A new certificate is in force: chain, sealed key, validity and when
-- renewal is due; the failure count and error are cleared.
update domains
set status = 'issued',
    cert_chain_pem = $2,
    cert_key_sealed = $3,
    not_before = $4,
    not_after = $5,
    renew_after = $6,
    last_error = null,
    failures = 0,
    next_attempt_at = $6,
    updated_at = (now() at time zone 'utc')
where domain = $1
returning domain;
