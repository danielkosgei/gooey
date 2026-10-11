--- migration:up

-- HTTPS for app domains (docs/edge-tls.md). One row per domain attached to
-- an app - or the platform wildcard (`*.<platform domain>`, no app) -
-- holding its certificate and where issuance stands. The edge proxy serves
-- what is here; nothing is ever issued for a name that has no row, so a
-- stranger pointing DNS at the edge can't trigger issuance.
--
-- `cert_status`/`domain_kind` labels are chosen not to collide with other
-- enums' squirrel constructors (no `pending`/`failed` - see the
-- create_hot_upgrade_attempts migration).
create type cert_status as enum (
  'awaiting_dns',  -- attached, but the name doesn't resolve to the edge yet
  'issuing',       -- first certificate being obtained
  'issued',        -- serving a valid certificate
  'renewing',      -- serving a valid certificate, a new one being obtained
  'issue_failed',  -- last attempt failed (see last_error); retried with backoff
  'caa_blocked'    -- a CAA record forbids our CA; needs the owner to fix DNS
);
create type domain_kind as enum ('custom', 'platform_wildcard');

create table domains (
  -- Lowercase, IDNA/punycode (ASCII) form; `*.example.com` for a wildcard.
  domain text primary key,
  app_id uuid references applications (id) on delete cascade,
  kind domain_kind not null default 'custom',
  -- The port the app listens on, for the edge to forward to.
  target_port int not null default 8080,
  status cert_status not null default 'awaiting_dns',
  cert_chain_pem text,
  -- The certificate's private key, sealed (AES-256-GCM) with the
  -- control plane's certificate key - never stored in the clear.
  cert_key_sealed bytea,
  not_before timestamp,
  not_after timestamp,
  -- When renewal is due: ACME Renewal Info's window if the CA offers one,
  -- else 2/3 of the way through the certificate's lifetime.
  renew_after timestamp,
  last_error text,
  failures int not null default 0,
  next_attempt_at timestamp not null default (now() at time zone 'utc'),
  -- The issuance lease: one issuer per domain at a time, across every
  -- control-plane node.
  lease_owner text,
  lease_until timestamp,
  created_at timestamp not null default (now() at time zone 'utc'),
  updated_at timestamp not null default (now() at time zone 'utc'),
  constraint domains_app_required check (kind = 'platform_wildcard' or app_id is not null)
);

create index domains_app_id_idx on domains (app_id);

-- The ACME account per directory (staging, production, Pebble...): created
-- once and reused for every order - never regenerated, its key is a
-- long-lived secret (sealed like certificate keys).
create table acme_accounts (
  directory_url text primary key,
  account_url text not null,
  key_sealed bytea not null,
  created_at timestamp not null default (now() at time zone 'utc')
);

-- Pending HTTP-01 answers. Shared storage rather than one node's memory:
-- DNS may send the CA to any edge node, and every one must be able to
-- answer (each also caches them, pushed from the control plane).
create table acme_challenges (
  token text primary key,
  key_authorization text not null,
  domain text not null,
  expires_at timestamp not null
);

--- migration:down

drop table acme_challenges;
drop table acme_accounts;
drop table domains;
drop type domain_kind;
drop type cert_status;

--- migration:end
