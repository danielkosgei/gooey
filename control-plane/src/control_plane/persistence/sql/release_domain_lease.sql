update domains
set lease_owner = null, lease_until = null
where domain = $1 and lease_owner = $2
returning domain;
