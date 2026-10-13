//// Certificates end to end against Pebble, Let's Encrypt's test CA
//// (`scripts/start-pebble.sh` - see docs/edge-tls.md §Testing): the real
//// issuer orders over ACME, Pebble validates HTTP-01 by connecting to the
//// real edge proxy (running in this VM, subscribed to the real gateway)
//// on :5002, DNS-01 through pebble-challtestsrv, and every HTTPS request
//// here verifies the edge's certificate against Pebble's root the way a
//// browser would.
////
//// Fixtures are committed rather than rolled back: the issuer, the
//// gateway and the edge's lookups all need to see them from their own
//// connections. Each test uses fresh random names and deletes its rows.

import control_plane/certs/cli
import control_plane/certs/config.{type Config, CaBundle, ChallTestSrv, Config}
import control_plane/certs/issuer
import control_plane/certs/scheduler
import control_plane/certs/sealed
import control_plane/edge/gateway
import control_plane/persistence/applications
import control_plane/persistence/db
import control_plane/persistence/domains
import control_plane/persistence/ids
import control_plane/persistence/instances
import control_plane/persistence/nodes
import control_plane/persistence/organizations
import control_plane/persistence/placements
import control_plane/persistence/projects
import control_plane/persistence/regions
import control_plane/persistence/releases
import envoy
import gleam/bit_array
import gleam/erlang/process.{type Pid}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/string
import gleam/time/timestamp
import pog
import youid/uuid

const directory = "https://localhost:14000/dir"

/// Pebble's HTTP-01 port (test/pebble/pebble-config.json).
const pebble_http_port = 5002

pub fn a_new_domain_is_issued_and_served_over_https_test() {
  use env <- with_env(None)
  let domain = attach(env, "shop")

  let assert Ok(issuer.Issued(..)) =
    issuer.run(issuer_deps(env), domain, issuer.Forced)

  let assert Ok(row) = domains.get(env.db, domain)
  assert row.status == domains.Issued
  assert row.failures == 0
  let assert Some(chain) = row.cert_chain_pem
  let assert Some(not_before) = row.not_before
  let assert Some(not_after) = row.not_after
  let assert Some(renew_after) = row.renew_after
  // Pebble offers ACME Renewal Info, so renewal falls in its window -
  // in any case after issuance and before expiry.
  assert timestamp.compare(not_before, renew_after) == order.Lt
  assert timestamp.compare(renew_after, not_after) == order.Lt
  // The private key is stored sealed, bound to its domain: it opens
  // with the seal key for this row and no other.
  let assert Some(key_sealed) = row.cert_key_sealed
  let assert Ok(_) =
    sealed.unseal(
      env.config.seal_key,
      key_sealed,
      bit_array.from_string(domain),
    )
  let assert Error(_) =
    sealed.unseal(
      env.config.seal_key,
      key_sealed,
      bit_array.from_string("other.test"),
    )

  // The edge was told (no restart, no poll) and serves it.
  let assert Ok(served) = wait_for_edge_leaf(domain, <<>>, 5000)
  assert served == chain_leaf(chain)

  let assert Ok(#(status, body, leaf)) =
    https_get(env.https_port, domain, domain, "/hello", env.roots)
  assert status == 200
  assert body == "hello from the app"
  assert leaf == chain_leaf(chain)
  let assert Ok(head) = upstream_request()
  assert string.starts_with(head, "GET /hello HTTP/1.1\r\n")
  // Header names are case-insensitive; the edge sends them lowercase.
  let head = string.lowercase(head)
  assert string.contains(head, "x-forwarded-proto: https\r\n")
  assert string.contains(head, "x-forwarded-host: " <> domain <> "\r\n")
  assert string.contains(head, "x-forwarded-for: 127.0.0.1\r\n")
}

pub fn a_dry_run_renewal_validates_for_real_and_changes_nothing_test() {
  use env <- with_env(None)
  let domain = attach(env, "dry")
  let assert Ok(issuer.Issued(..)) =
    issuer.run(issuer_deps(env), domain, issuer.Forced)
  let assert Ok(before) = domains.get(env.db, domain)
  let assert Ok(served_before) = wait_for_edge_leaf(domain, <<>>, 5000)

  let assert Ok(issuer.DryRunPassed(names:, ..)) =
    issuer.run(issuer_deps(env), domain, issuer.DryRun)

  assert names == [domain]
  let assert Ok(after) = domains.get(env.db, domain)
  assert after.cert_chain_pem == before.cert_chain_pem
  assert after.cert_key_sealed == before.cert_key_sealed
  assert after.not_after == before.not_after
  assert after.renew_after == before.renew_after
  assert after.status == domains.Issued
  assert edge_leaf(domain) == Ok(served_before)
}

/// The forced renewal: a new certificate with a later expiry is stored
/// and swapped in while requests keep coming - none of them fails, and a
/// connection opened before the swap finishes on the old certificate.
pub fn a_forced_renewal_swaps_the_certificate_under_live_traffic_test() {
  use env <- with_env(None)
  let domain = attach(env, "renew")
  let assert Ok(issuer.Issued(not_after: first_expiry, ..)) =
    issuer.run(issuer_deps(env), domain, issuer.Forced)
  let assert Ok(old_leaf) = wait_for_edge_leaf(domain, <<>>, 5000)

  let assert Ok(open) = https_open(env.https_port, domain, env.roots, 5000)
  let load = hammer(env.https_port, domain, domain, env.roots)
  // A second's gap so the new certificate's validity is measurably later.
  process.sleep(1100)
  let assert Ok(issuer.Issued(not_after: second_expiry, ..)) =
    issuer.run(issuer_deps(env), domain, issuer.Forced)
  let assert Ok(new_leaf) = wait_for_edge_leaf(domain, old_leaf, 5000)
  process.sleep(300)
  let #(succeeded, failures) = hammer_stop(load)

  assert timestamp.compare(first_expiry, second_expiry) == order.Lt
  assert new_leaf != old_leaf
  assert failures == []
  assert succeeded > 0

  let assert Ok(#(200, _, leaf)) = https_send_get(open, domain, "/")
  https_close(open)
  assert leaf == old_leaf

  let assert Ok(#(200, _, leaf)) =
    https_get(env.https_port, domain, domain, "/", env.roots)
  assert leaf == new_leaf
}

pub fn a_caa_record_naming_another_ca_blocks_issuance_test() {
  use env <- with_env(None)
  let domain = attach(env, "caa")
  let assert Ok(Nil) =
    challtestsrv(
      "/add-caa",
      "{\"host\":\""
        <> domain
        <> ".\",\"policies\":[{\"tag\":\"issue\",\"value\":\"otherca.example\"}]}",
    )

  let assert Error(reason) = issuer.run(issuer_deps(env), domain, issuer.Forced)

  assert string.contains(reason, "otherca.example")
  let assert Ok(row) = domains.get(env.db, domain)
  assert row.status == domains.CaaBlocked
  assert row.failures == 1
  assert row.cert_chain_pem == None
  // Backed off: the scheduler won't try again straight away.
  assert timestamp.compare(row.next_attempt_at, timestamp.system_time())
    == order.Gt
}

pub fn a_name_not_yet_pointed_at_the_edge_is_not_ordered_test() {
  use env <- with_env(None)
  let domain = attach(env, "elsewhere")
  let assert Ok(Nil) =
    challtestsrv(
      "/add-a",
      "{\"host\":\"" <> domain <> ".\",\"addresses\":[\"10.9.9.9\"]}",
    )

  let assert Error(reason) = issuer.run(issuer_deps(env), domain, issuer.Forced)

  assert string.contains(reason, "10.9.9.9")
  let assert Ok(row) = domains.get(env.db, domain)
  assert row.status == domains.AwaitingDns
  assert row.cert_chain_pem == None
}

/// The platform wildcard comes from DNS-01, and every app's
/// `<name>.<platform domain>` is served from it.
pub fn the_platform_wildcard_is_issued_over_dns01_test() {
  let platform = "plat" <> suffix() <> ".test"
  use env <- with_env(Some(platform))
  let wildcard = "*." <> platform
  let assert Ok(Nil) = domains.attach_platform_wildcard(env.db, wildcard)
  // An app's name under it, attached for routing only.
  let app_name = "app." <> platform
  let assert Ok(_) = domains.attach(env.db, app_name, env.app_id, 8080)

  let assert Ok(issuer.Issued(..)) =
    issuer.run(issuer_deps(env), wildcard, issuer.Forced)
  // The app's own name is never ordered separately.
  let assert Ok(issuer.Skipped(_)) =
    issuer.run(issuer_deps(env), app_name, issuer.Forced)

  let assert Ok(row) = domains.get(env.db, wildcard)
  let assert Some(chain) = row.cert_chain_pem
  let assert Ok(_) = wait_for_edge_leaf(wildcard, <<>>, 5000)
  let assert Ok(#(status, _, leaf)) =
    https_get(env.https_port, app_name, app_name, "/", env.roots)
  assert status == 200
  assert leaf == chain_leaf(chain)
  delete_domain(env, wildcard)
}

/// Nobody runs the issuer here: a scan finds the new domain due and
/// issues it, and the edge serves it.
pub fn the_scheduler_issues_a_newly_attached_domain_test() {
  use env <- with_env(None)
  let domain = attach(env, "scheduled")
  let assert Ok(started) =
    scheduler.start(env.pool, env.config, process.new_name("cert_scheduler"))
  process.send(started.data, scheduler.Scan)

  let found = wait_for_edge_leaf(domain, <<>>, 20_000)
  process.unlink(started.pid)
  process.kill(started.pid)

  let assert Ok(_) = found
  // The issuer tells the edge, then gives its lease back.
  let row = wait_for_row(env, domain, fn(row) { row.lease_owner == None }, 50)
  assert row.status == domains.Issued
  assert row.lease_until == None
}

/// The operator's commands, configured from the environment exactly as
/// the control plane is: a dry run that touches nothing, then a real
/// renewal that the running gateway pushes to the edge on its own (the
/// CLI's VM can't notify it).
pub fn the_renew_command_dry_runs_and_renews_test() {
  use env <- with_env(None)
  let domain = attach(env, "cli")
  set_cli_env(env.config)

  let assert Ok(dry) = cli.run(["renew", domain, "--dry-run"])
  assert string.contains(dry, "dry run passed for " <> domain)
  let assert Ok(row) = domains.get(env.db, domain)
  assert row.cert_chain_pem == None
  assert row.status == domains.AwaitingDns

  let assert Ok(renewed) = cli.run(["renew", domain])
  assert string.starts_with(renewed, "renewed " <> domain)
  let assert Ok(listing) = cli.run(["list"])
  assert string.contains(listing, domain <> "  issued  valid until ")
  // Picked up by the gateway's resync (every second here).
  let assert Ok(_) = wait_for_edge_leaf(domain, <<>>, 5000)
  let assert Ok(#(200, _, _)) =
    https_get(env.https_port, domain, domain, "/", env.roots)

  let assert Error(_) = cli.run(["renew", "not a domain!"])
  let assert Error(_) = cli.run(["frobnicate"])
  Nil
}

// ------------------------------------------------------------------ setup

type Env {
  Env(
    db: pog.Connection,
    pool: process.Name(pog.Message),
    config: Config,
    https_port: Int,
    roots: List(BitArray),
    app_id: ids.ApplicationId,
    suffix: String,
  )
}

fn with_env(platform_domain: Option(String), run: fn(Env) -> Nil) -> Nil {
  let pool = process.new_name("edge_tls_test_db")
  let assert Ok(#(conn, db_pool)) =
    db.start_stoppable(db.config_from_env(pool) |> pog.pool_size(3))
    as "could not connect to the test database - is `docker compose up -d` running? See the root README."
  delete_leftovers(conn)
  let suffix = suffix()
  let fixture = create_fixture(conn, suffix)
  let config = test_config(platform_domain)
  let upstream = start_upstream()

  stop_registered("gooey_edge_gateway")
  let assert Ok(started) =
    gateway.start(gateway.Deps(
      db_pool: pool,
      seal_key: Some(config.seal_key),
      resolve: fn(_placement) { upstream },
      resync_ms: 1000,
    ))
  // Outlives this test's process; the next test stops it.
  process.unlink(started.pid)
  let https_port = start_edge(pebble_http_port)
  let env =
    Env(
      db: conn,
      pool:,
      config:,
      https_port:,
      roots: pebble_root(),
      app_id: fixture.app,
      suffix:,
    )
  run(env)
  stop_edge()
  stop_registered("gooey_edge_gateway")
  delete_fixture(conn, fixture)
  db.stop(db_pool)
}

fn test_config(platform_domain: Option(String)) -> Config {
  Config(
    directory_url: directory,
    dry_run_directory: directory,
    trust: CaBundle("test/pebble/certs/pebble.minica.pem"),
    // Pebble refuses contact addresses at reserved domains.
    contact: [],
    // Fixed, so the ACME account stored by an earlier run still unseals.
    seal_key: <<"edge-tls-test seal key 32 bytes!":utf8>>,
    edge_addresses: ["127.0.0.1"],
    nameserver: Some(#("127.0.0.1", 8053)),
    caa_identifiers: ["pebble.letsencrypt.org"],
    platform_domain:,
    dns01: Some(ChallTestSrv("http://localhost:8055")),
    dns01_propagation_ms: 0,
    scan_interval_ms: 3_600_000,
    order_timeout_ms: 30_000,
    poll_ms: 200,
    lease_seconds: 60,
  )
}

/// The domain's row once `ready` holds (polling for up to `tries` * 100ms).
fn wait_for_row(
  env: Env,
  domain: String,
  ready: fn(domains.Domain) -> Bool,
  tries: Int,
) -> domains.Domain {
  let assert Ok(row) = domains.get(env.db, domain)
  case ready(row) || tries <= 0 {
    True -> row
    False -> {
      process.sleep(100)
      wait_for_row(env, domain, ready, tries - 1)
    }
  }
}

fn set_cli_env(config: Config) -> Nil {
  envoy.set(
    "GOOEY_CERT_SEAL_KEY",
    bit_array.base64_encode(config.seal_key, True),
  )
  envoy.set("GOOEY_ACME_DIRECTORY", directory)
  envoy.set("GOOEY_ACME_CA_BUNDLE", "test/pebble/certs/pebble.minica.pem")
  envoy.set("GOOEY_EDGE_ADDRESSES", "127.0.0.1")
  envoy.set("GOOEY_DNS_SERVER", "127.0.0.1:8053")
  envoy.set("GOOEY_ACME_CAA_IDENTIFIERS", "pebble.letsencrypt.org")
}

fn issuer_deps(env: Env) -> issuer.Deps {
  issuer.Deps(
    db: env.db,
    config: env.config,
    owner: "edge_tls_test",
    notify: gateway.notify,
  )
}

/// Attaches `<label><suffix>.test` to the fixture app.
fn attach(env: Env, label: String) -> String {
  let domain = label <> env.suffix <> ".test"
  let assert Ok(_) = domains.attach(env.db, domain, env.app_id, 8080)
  domain
}

fn suffix() -> String {
  "-" <> int.to_string(int.random(1_000_000_000))
}

type Fixture {
  Fixture(
    org: ids.OrgId,
    region: ids.RegionId,
    node: ids.NodeId,
    app: ids.ApplicationId,
  )
}

/// An app with one running instance, so its domains have a route.
fn create_fixture(conn: pog.Connection, suffix: String) -> Fixture {
  let assert Ok(org) =
    organizations.create(conn, "edge-tls" <> suffix, uuid.v4())
  let assert Ok(project) = projects.create(conn, org.id, "web")
  let assert Ok(app) =
    applications.create(conn, project.id, "web", "https://example.com/w", "")
  let assert Ok(region) = regions.create(conn, "edge-tls" <> suffix, "test")
  let assert Ok(node) =
    nodes.create(
      conn,
      region,
      "edge-tls" <> suffix,
      "edge-tls" <> suffix <> "@test",
      "test-mesh-public-key",
      "0.1.0",
      1000,
      2048,
      "cookie",
      51_820,
    )
  // A new node is `unreachable` until it connects: this one has.
  let assert Ok(_) = nodes.update_health(conn, node.id, nodes.Healthy)
  let assert Ok(release) =
    releases.create(conn, app.id, "pending", releases.Cold, uuid.v4())
  let assert Ok(release) =
    releases.update_status(conn, release.id, releases.Built)
  let assert Ok(placement) =
    placements.upsert(conn, app.id, region.id, release.id, 1)
  let assert Ok(instance) =
    instances.create(conn, placement.id, node.id, release.id)
  let assert Ok(_) =
    instances.update_status(conn, instance.id, instances.Running)
  Fixture(org: org.id, region: region.id, node: node.id, app: app.id)
}

fn delete_fixture(conn: pog.Connection, fixture: Fixture) -> Nil {
  // Instances hold on to their release (`on delete restrict`), so they go
  // first; the organization then cascades down to the app, its releases,
  // placement and domains.
  let _ =
    pog.query("delete from instances where node_id = $1::uuid")
    |> pog.parameter(pog.text(ids.node_id_to_string(fixture.node)))
    |> pog.execute(conn)
  delete_where(conn, "organizations", ids.org_id_to_string(fixture.org))
  delete_where(conn, "nodes", ids.node_id_to_string(fixture.node))
  delete_where(conn, "regions", ids.region_id_to_string(fixture.region))
}

/// Whatever an earlier run that failed part-way left behind - including
/// due domains the scheduler test would otherwise queue behind.
fn delete_leftovers(conn: pog.Connection) -> Nil {
  [
    "delete from instances where node_id in
       (select id from nodes where hostname like 'edge-tls-%')",
    "delete from organizations where name like 'edge-tls-%'",
    "delete from nodes where hostname like 'edge-tls-%'",
    "delete from regions where name like 'edge-tls-%'",
    "delete from domains where domain like '*.plat-%.test'",
  ]
  |> list.each(fn(sql) {
    let _ = pog.query(sql) |> pog.execute(conn)
    Nil
  })
}

fn delete_domain(env: Env, domain: String) -> Nil {
  let _ = domains.detach(env.db, domain)
  Nil
}

fn delete_where(conn: pog.Connection, table: String, id: String) -> Nil {
  let _ =
    pog.query("delete from " <> table <> " where id = $1::uuid")
    |> pog.parameter(pog.text(id))
    |> pog.execute(conn)
  Nil
}

fn https_get(
  port: Int,
  sni: String,
  host: String,
  path: String,
  roots: List(BitArray),
) -> Result(#(Int, String, BitArray), String) {
  case ffi_https_get(port, sni, host, path, roots) {
    Ok(#(status, body, leaf)) -> Ok(#(status, text(body), leaf))
    Error(e) -> Error(e)
  }
}

fn https_send_get(
  socket: TlsSocket,
  host: String,
  path: String,
) -> Result(#(Int, String, BitArray), String) {
  case ffi_https_send_get(socket, host, path) {
    Ok(#(status, body, leaf)) -> Ok(#(status, text(body), leaf))
    Error(e) -> Error(e)
  }
}

fn upstream_request() -> Result(String, Nil) {
  case ffi_upstream_request() {
    Ok(head) -> Ok(text(head))
    Error(Nil) -> Error(Nil)
  }
}

fn text(bits: BitArray) -> String {
  let assert Ok(s) = bit_array.to_string(bits)
  s
}

type TlsSocket

@external(erlang, "edge_tls_test_ffi", "start_edge")
fn start_edge(http_port: Int) -> Int

@external(erlang, "edge_tls_test_ffi", "stop_edge")
fn stop_edge() -> Nil

@external(erlang, "edge_tls_test_ffi", "stop_registered")
fn stop_registered_atom(name: a) -> Nil

fn stop_registered(name: String) -> Nil {
  stop_registered_atom(binary_to_atom(name))
}

@external(erlang, "erlang", "binary_to_atom")
fn binary_to_atom(name: String) -> a

@external(erlang, "edge_tls_test_ffi", "start_upstream")
fn start_upstream() -> #(String, Int)

@external(erlang, "edge_tls_test_ffi", "upstream_request")
fn ffi_upstream_request() -> Result(BitArray, Nil)

@external(erlang, "edge_tls_test_ffi", "pebble_root")
fn pebble_root() -> List(BitArray)

@external(erlang, "edge_tls_test_ffi", "https_get")
fn ffi_https_get(
  port: Int,
  sni: String,
  host: String,
  path: String,
  roots: List(BitArray),
) -> Result(#(Int, BitArray, BitArray), String)

@external(erlang, "edge_tls_test_ffi", "https_open")
fn https_open(
  port: Int,
  sni: String,
  roots: List(BitArray),
  timeout: Int,
) -> Result(TlsSocket, String)

@external(erlang, "edge_tls_test_ffi", "https_send_get")
fn ffi_https_send_get(
  socket: TlsSocket,
  host: String,
  path: String,
) -> Result(#(Int, BitArray, BitArray), String)

@external(erlang, "edge_tls_test_ffi", "https_close")
fn https_close(socket: TlsSocket) -> Nil

@external(erlang, "edge_tls_test_ffi", "chain_leaf")
fn chain_leaf(chain: String) -> BitArray

@external(erlang, "edge_tls_test_ffi", "edge_leaf")
fn edge_leaf(domain: String) -> Result(BitArray, Nil)

@external(erlang, "edge_tls_test_ffi", "wait_for_edge_leaf")
fn wait_for_edge_leaf(
  domain: String,
  not: BitArray,
  timeout_ms: Int,
) -> Result(BitArray, Nil)

@external(erlang, "edge_tls_test_ffi", "challtestsrv")
fn challtestsrv(path: String, json: String) -> Result(Nil, String)

@external(erlang, "edge_tls_test_ffi", "hammer")
fn hammer(port: Int, sni: String, host: String, roots: List(BitArray)) -> Pid

@external(erlang, "edge_tls_test_ffi", "hammer_stop")
fn hammer_stop(load: Pid) -> #(Int, List(String))
