insert into acme_challenges (token, key_authorization, domain, expires_at)
values ($1, $2, $3, $4)
on conflict (token) do update
  set key_authorization = excluded.key_authorization,
      domain = excluded.domain,
      expires_at = excluded.expires_at
returning token;
