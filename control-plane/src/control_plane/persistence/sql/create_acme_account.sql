-- First writer wins: if another node registered the account concurrently,
-- nothing is inserted and the caller re-reads the stored one.
insert into acme_accounts (directory_url, account_url, key_sealed)
values ($1, $2, $3)
on conflict (directory_url) do nothing
returning directory_url;
