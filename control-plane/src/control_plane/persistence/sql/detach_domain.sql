delete from domains
where domain = $1
returning domain;
