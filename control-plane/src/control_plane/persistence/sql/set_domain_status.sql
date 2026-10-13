-- Records where issuance stands, without touching the certificate itself.
update domains
set status = $2,
    last_error = nullif($3, ''),
    failures = $4,
    next_attempt_at = $5,
    updated_at = (now() at time zone 'utc')
where domain = $1
returning domain;
