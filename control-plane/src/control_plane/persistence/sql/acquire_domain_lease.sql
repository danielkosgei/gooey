-- Takes the issuance lease for one domain if nobody else holds a live one
-- (or this owner already does): at most one issuer per domain across all
-- control-plane nodes. No row back = someone else holds it.
update domains
set lease_owner = $2,
    lease_until = (now() at time zone 'utc') + make_interval(secs => $3)
where domain = $1
  and (lease_until is null or lease_until < (now() at time zone 'utc') or lease_owner = $2)
returning domain;
