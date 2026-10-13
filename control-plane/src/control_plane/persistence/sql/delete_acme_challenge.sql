delete from acme_challenges
where token = $1
returning token;
