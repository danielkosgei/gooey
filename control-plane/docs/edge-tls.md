# HTTPS for app domains: edge TLS and ACME certificates

Status: **implemented and verified against Pebble** (Let's Encrypt's test
CA), end to end through a real edge proxy - see §8. Not yet run against
real Let's Encrypt or in front of a real Firecracker VM (§9).

Two halves:

- **The control plane** obtains and renews certificates over ACME
  (`src/control_plane/certs/`), stores them (private keys sealed), and
  pushes them to the edges.
- **The edge proxy** (`edge-proxy/`, its own Gleam/OTP release) terminates
  TLS with a certificate picked per SNI name, answers HTTP-01 challenges,
  redirects plain HTTP to HTTPS, and routes requests to the app
  (`docs/edge-routing.md`).

Issuance never happens on the request path: the edge only serves what the
control plane has already issued, for names someone attached.

## 1. Data model

Migration `20261010120000-create_domains_and_certificates`:

- `domains` - one row per name attached to an app (`custom`), plus the
  platform wildcard (`platform_wildcard`, `*.<platform domain>`, no app).
  Names are stored normalised: lowercase IDNA A-labels (punycode), no
  trailing dot (`certs/names.gleam` → `idna:encode/2` with UTS #46 and
  STD3 rules). Each row carries:
  - the certificate (`cert_chain_pem`, plus `cert_key_sealed` - the
    private key, AES-256-GCM sealed);
  - its validity (`not_before`, `not_after`) and `renew_after`;
  - where issuance stands (`status`, `last_error`, `failures`,
    `next_attempt_at`);
  - the issuance lease (`lease_owner`, `lease_until`).
- `acme_accounts` - one ACME account per directory URL, key sealed.
  Created once and reused for every order, never regenerated.
- `acme_challenges` - pending HTTP-01 answers, in shared storage so any
  edge node can answer whichever one the CA's request lands on.

`status` is for the UI and alerts:

| Status | Meaning |
|---|---|
| `awaiting_dns` | Attached, but the name doesn't resolve (only) to the edge yet. |
| `issuing` | The first certificate is being ordered. |
| `issued` | Serving a valid certificate. |
| `renewing` | Serving a valid certificate while a new one is ordered. |
| `issue_failed` | The last attempt failed (`last_error`); it is retried with backoff. |
| `caa_blocked` | A CAA record forbids our CA. Only the domain's owner can fix it. |

## 2. Issuance (`certs/issuer.gleam`)

One order for one domain:

1. **Lease.** Take the domain's lease (`acquire_domain_lease.sql`): one
   issuer per domain across every control-plane node. A crashed issuer's
   lease simply expires (`GOOEY_CERT_LEASE_SECONDS`, 600s by default).
   Under the lease the row is re-read, and a scheduled run that finds the
   domain no longer due stops there.
2. **Pre-checks** (`certs/preflight.gleam`), so a domain that can't
   succeed doesn't spend the CA's failed-validation allowance:
   - For HTTP-01, the name must resolve, and only to the edge's addresses
     (`GOOEY_EDGE_ADDRESSES`). If it doesn't, the status becomes
     `awaiting_dns`, with the addresses it does resolve to as the error.
   - The CAA record set nearest up the tree (RFC 8659) must allow our CA
     (`issue`, or `issuewild` for a wildcard). If it doesn't, the status
     becomes `caa_blocked`, with an error naming the CAs it does allow.
3. **Account.** Load the account for the directory and unseal its key, or
   register one (`newAccount` is idempotent for a known key) and store
   it. If two issuers race to register, the stored one wins.
4. **Order.** Run the order (`control_plane_acme_ffi.erl`, a small
   RFC 8555 client: ES256 JWS, nonces, `badNonce` retried):
   - HTTP-01 for custom domains: the answer is written to
     `acme_challenges`, then pushed to the edges.
   - DNS-01 for the wildcard: a TXT record through the DNS provider's API
     (`certs/dns01.gleam`: Cloudflare; pebble-challtestsrv in tests).
   - Every challenge is presented before the CA is told to validate.
   - The chain is polled, finalized with a CSR for a **fresh** P-256 key
     (never reused across renewals), downloaded, and checked against the
     names and the key.
   - Challenges are cleaned up whatever happened.
5. **Store.** Seal the key bound to the domain (AAD = the name, so a
   sealed key copied onto another row won't unseal), store the chain,
   set `renew_after` (§3), clear the failure count.
6. **Broadcast.** Tell the gateway, which pushes the new certificate to
   every subscribed edge (§5).

**On failure:**

- `failures` goes up, and `next_attempt_at` is set by exponential backoff
  with jitter: 1 minute doubling to a 6-hour cap, randomised over the
  upper half. That keeps a broken domain well inside Let's Encrypt's
  5-failed-validations-per-hour limit.
- `last_error` keeps the CA's own problem type and detail, e.g.
  `urn:ietf:params:acme:error:connection: ...`.
- The CA's own CAA verdict (`error:caa`) also becomes `caa_blocked`.

**Wildcards:**

- Names covered by the platform wildcard (exactly one label under
  `GOOEY_PLATFORM_DOMAIN`) are never ordered separately; the wildcard
  serves them.
- The wildcard row is created automatically once a platform domain and a
  DNS-01 provider are configured.
- Only `*.<platform>` is ordered, not the apex.

## 3. Renewal (`certs/renewal.gleam`, `certs/scheduler.gleam`)

`renew_after` is set when a certificate is stored:

- If the CA offers **ACME Renewal Info** (RFC 9773; Let's Encrypt and
  Pebble both do), it is a random point inside the CA's suggested window.
  If that window has already opened, it is "now".
- Otherwise it is 2/3 of the way through the lifetime: 30 days before
  expiry for a 90-day certificate.

The scheduler (one per control-plane node, started from
`supervisor.gleam`):

- Scans hourly (`GOOEY_CERT_SCAN_INTERVAL_MS`).
- `renewal.due` picks rows that:
  - have no certificate, or are past `renew_after`;
  - are past any backoff;
  - are not leased by someone else;
  - are not covered by the platform wildcard.
- Each due domain gets its own issuer process, at most 4 in flight per
  node. When there's a backlog, it rescans as soon as an issuer finishes.

`renewal.due`, `renew_after` and `backoff_seconds` are pure functions of
`now`, so their tests run on a fake clock (`test/.../renewal_test.gleam`).

## 4. The edge proxy (`edge-proxy/`)

**HTTPS listener (`GOOEY_EDGE_HTTPS_PORT`, 443).**

- TLS 1.3 and 1.2 only. For 1.2, only ECDHE with AEAD ciphers.
- ALPN offers `h2` and `http/1.1` (cowboy speaks both).
- The certificate comes from the listener's `sni_fun`
  (`edge_proxy_store:sni/1`), which is a lookup in an ETS table:
  - exact name first, then the wildcard one label up;
  - nothing else - no message to any process, no I/O, and never
    issuance.
- A name with no certificate, or no SNI at all, gets the **default
  certificate**: self-signed, generated at boot, for no real name. It is
  never another customer's.
- **421 Misdirected Request** is returned when the handshake fell back to
  the default certificate, or the `Host` needs a different certificate
  than the connection's (a wildcard covers every name it matches, so one
  connection may carry several). So nothing is ever forwarded under the
  wrong certificate.
- After that, the request is routed: `docs/edge-routing.md`.

**HTTP listener (`GOOEY_EDGE_HTTP_PORT`, 80).**

- `/.well-known/acme-challenge/<token>` is answered for any host. The
  answer comes from the ETS cache, falling back to asking the gateway
  (which reads `acme_challenges`). This path is never redirected.
- Everything else gets a 301 to `https://<host><path>`.

**Swapping a certificate.**

- A new certificate replaces the ETS entry; the next handshake gets it.
  There is no restart and no listener reload.
- Connections already through their handshake keep the old one until
  they close.
- §8 checks this under continuous traffic.

**OCSP stapling is deliberately not done.** Let's Encrypt has ended OCSP,
and short-lived certificates make it moot.

## 5. Edge ↔ control plane

The edges are a separate release, connected over **distributed Erlang**.
They must run as distributed nodes sharing the control plane's cookie,
e.g. `ERL_FLAGS="-name edge@<host> -setcookie <cookie>"`.

**Subscribing.**

- Each edge's `edge_proxy_control` subscribes to the registered process
  `gooey_edge_gateway` on one of `GOOEY_CONTROL_PLANE_NODES`, tried in
  turn.
- It gets a snapshot (every certificate, unsealed, every live challenge,
  and the routing table), then a push for each change.
- If the gateway goes away, the edge keeps serving what it has and
  resubscribes with jittered backoff. The fresh snapshot covers anything
  it missed.

**What the gateway does** (`edge/gateway.gleam`):

- Pushes what the local issuer reports, at once.
- Every 30 seconds, compares the stored certificates with what it last
  pushed and sends the difference. That covers certificates stored by
  another control-plane node, by the CLI, or removed by `detach`.
- Answers challenge lookups, and keeps the routing table current
  (`docs/edge-routing.md` §2).

The wire format is plain Erlang terms, documented in
`control_plane_edge_gateway_ffi.erl`.

**Key handling.**

- Private keys are sealed at rest under `GOOEY_CERT_SEAL_KEY`
  (32 bytes, base64).
- They exist unsealed only in the gateway's messages and in each edge's
  memory (ETS), never on an edge's disk.
- Distributed Erlang traffic is not encrypted by itself: **run it over the
  WireGuard mesh** (`docs/wireguard-mesh.md`) or TLS distribution, never
  over the open internet.

## 6. Forwarding

Routing a request to an instance - the routing table, target selection,
the upstream connection pool, WebSockets, deploys - is
`docs/edge-routing.md`.

## 7. Configuration and operations

**Control plane.**

| Setting | Effect / default |
|---|---|
| `GOOEY_CERT_SEAL_KEY` | Required; certificates are off without it. |
| `GOOEY_ACME_DIRECTORY` | Let's Encrypt **staging** by default; set production explicitly. |
| `GOOEY_ACME_DRY_RUN_DIRECTORY` | Staging whenever the main directory is production. |
| `GOOEY_ACME_CA_BUNDLE` | Trust for a private ACME server (Pebble). |
| `GOOEY_ACME_CONTACT` | ACME account contact. |
| `GOOEY_EDGE_ADDRESSES` | The edge's public IPs, for the DNS pre-check. |
| `GOOEY_DNS_SERVER` | Resolver for the pre-checks. |
| `GOOEY_ACME_CAA_IDENTIFIERS` | `letsencrypt.org` |
| `GOOEY_PLATFORM_DOMAIN` | The platform domain served by the wildcard. |
| `GOOEY_CLOUDFLARE_API_TOKEN`, `GOOEY_CLOUDFLARE_ZONE_ID` | DNS-01 through Cloudflare (the token needs DNS edit on the zone). |
| `GOOEY_CHALLTESTSRV_URL` | DNS-01 through pebble-challtestsrv, for tests. |
| `GOOEY_DNS01_PROPAGATION_MS` | 15s |
| `GOOEY_CERT_SCAN_INTERVAL_MS` | 1h |
| `GOOEY_ACME_ORDER_TIMEOUT_MS` | 5m |
| `GOOEY_ACME_POLL_MS` | 2s |
| `GOOEY_CERT_LEASE_SECONDS` | 600 |

**Edge.**

| Setting | Default |
|---|---|
| `GOOEY_EDGE_HTTPS_PORT` | 443 |
| `GOOEY_EDGE_HTTP_PORT` | 80 |
| `GOOEY_CONTROL_PLANE_NODES` | none |

The routing and connection settings are in `docs/edge-routing.md` §9.

**Operator commands** (`certs/cli.gleam`; same environment as the control
plane, until the API exists):

```sh
gleam run -m control_plane/certs/cli -- attach shop.example.com <app id> [port]
gleam run -m control_plane/certs/cli -- list
gleam run -m control_plane/certs/cli -- renew shop.example.com --dry-run
gleam run -m control_plane/certs/cli -- renew shop.example.com
gleam run -m control_plane/certs/cli -- detach shop.example.com
```

- `renew --dry-run` places a real order against the dry-run directory,
  with real validation through the live edges, then throws the
  certificate away. It changes nothing about the domain.
- `renew` replaces the certificate now. The edges get it within the
  gateway's 30s resync.

## 8. Testing

`edge-proxy` (`gleam test`, no services needed):

- **`sni_test`.** The `sni_fun`'s choices:
  - exact over wildcard, and a wildcard covering one label only;
  - case and trailing dot;
  - the default certificate for unknown or missing names;
  - replacement and snapshots;
  - still answering while the table's owner is suspended, which shows it
    never waits on a process.
- **`tls_test`.** Real sockets:
  - 421 for unknown SNI, missing SNI and a Host that needs another
    certificate; a wildcard authoritative for every name it covers;
  - TLS 1.1 refused by the server (`protocol_version`); ALPN `h2` and
    `http/1.1`, and HTTP/2 end to end;
  - the HTTP redirect, and challenges served (cached) without
    redirecting;
  - a certificate swap that an open connection survives.

Routing, forwarding, WebSockets and deploys are tested in the same project
(`docs/edge-routing.md` §10).

`control-plane`:

- **`renewal_test`** - the renewal picker and backoff on a fake clock.
- **`gateway_test`** - the guest address formula.
- **`edge_tls_test`** - against **Pebble**, through a real edge (in the
  test VM) subscribed to the real gateway. Pebble validates HTTP-01 by
  connecting to the edge on :5002, and resolves every name to 127.0.0.1
  through challtestsrv. Every HTTPS request verifies the edge's
  certificate against Pebble's root, like a browser:
  - **Issue and serve.** A new domain is issued and served; the request
    reaches the app with `X-Forwarded-*`; the key is sealed and bound to
    its domain.
  - **Dry run.** A real order, after which the row and the served
    certificate are unchanged.
  - **Forced renewal under traffic.** A second certificate with a later
    `not_after` is swapped in while a load loop sends requests
    continuously: zero failures. A connection opened before the swap
    finishes on the old certificate; new ones get the new one.
  - **CAA.** A record naming another CA gives `caa_blocked` with backoff.
  - **DNS.** A name resolving elsewhere gives `awaiting_dns`, and no
    order is placed.
  - **Wildcard.** The platform wildcard is issued over DNS-01 and serves
    an app's subdomain.
  - **Scheduler.** It issues a newly attached domain by itself.
  - **CLI.** `renew --dry-run`, `renew` and `list` - the renewal reaches
    the edge through the gateway's resync.

  Pebble also rejects 5% of nonces on purpose, which exercises the
  `badNonce` retry.

Pebble runs natively: `scripts/start-pebble.sh` installs it with Go
(Linux only) and starts it with challtestsrv. CI does the same in
`.github/workflows/control-plane.yml`.

## 9. Not done / known gaps

- **Real Let's Encrypt** (staging or production) has not been run: it
  needs a public host with DNS pointing at it. Verified against Pebble
  only. The client follows RFC 8555/9773 as Let's Encrypt implements it,
  but expect to find something on the first real run.
- **Real Cloudflare** has not been called. The DNS-01 path is verified
  through challtestsrv; the Cloudflare provider is written to its v4 API
  but untested against it.
- **A deployed Firecracker VM behind the edge** has not been tested. In
  the tests the route resolves to a local stand-in app. Reaching a guest
  across hosts needs mesh routing that doesn't exist yet: the WireGuard mesh's
  `AllowedIPs` covers each node's `mesh_ip/32`, not its guest subnet
  `172.16.<slot>.0/24`, and nodes don't forward to their taps from the
  mesh. Until then the edge can only reach guests on its own host.
- **Routing** is built (`docs/edge-routing.md`); what it doesn't do yet is
  listed there.
- **No API endpoint** for attaching domains: the control-plane API is
  still a placeholder, so it's the CLI for now.
- **No seal-key rotation.** Rotating it means re-sealing every row.
- **No rate-limit bookkeeping beyond backoff.** Let's Encrypt's per-domain
  weekly limits aren't tracked: backoff and at most 4 orders in flight
  per node keep a fleet well under them, and dry runs never use
  production.
- **Clock skew.** Renewal decisions use the control plane's clock, so
  hosts must run NTP. A modest skew only shifts renewal times, which are
  weeks from expiry anyway.
- **The edge has no limits.** There is no connection cap or per-client
  rate limit (beyond header-read and handshake timeouts).
