//// Shared setup for tests that need a valid application/region to point
//// a foreign key at but aren't testing applications/regions themselves.

import control_plane/persistence/applications.{type Application}
import control_plane/persistence/nodes.{type Node}
import control_plane/persistence/organizations
import control_plane/persistence/projects
import control_plane/persistence/regions.{type Region}
import control_plane/persistence/releases.{type Release}
import pog
import youid/uuid

pub fn application(db: pog.Connection) -> Application {
  let assert Ok(org) = organizations.create(db, "Acme", uuid.v4())
  let assert Ok(project) = projects.create(db, org.id, "Website")
  let assert Ok(app) =
    applications.create(
      db,
      project.id,
      "web",
      "https://example.com/acme/web",
      "",
    )
  app
}

pub fn region(db: pog.Connection) -> Region {
  region_named(db, "eu-central")
}

pub fn region_named(db: pog.Connection, name: String) -> Region {
  let assert Ok(region) = regions.create(db, name, "hetzner")
  region
}

/// A node with placeholder mesh/capacity fields - the caller only needs
/// to care about `erlang_node_name` and `dist_cookie` for most tests, so
/// those are the ones exposed as arguments. `mesh_ip` is computed by
/// `nodes.create` itself now (see docs/wireguard-mesh.md), not supplied.
pub fn node(
  db: pog.Connection,
  region: Region,
  erlang_node_name: String,
  dist_cookie: String,
) -> Node {
  let assert Ok(node) =
    nodes.create(
      db,
      region,
      erlang_node_name,
      erlang_node_name,
      "test-mesh-public-key",
      "0.1.0",
      1000,
      2048,
      dist_cookie,
      51_820,
    )
  node
}

/// A `Built` release for `app` - what a `Placement`/`Instance` foreign
/// key needs to point at, and what `deploy.deploy_cold` itself refuses
/// to deploy anything else (see `deploy.gleam`'s `ReleaseNotBuilt`).
pub fn release(db: pog.Connection, app: Application) -> Release {
  let assert Ok(release) =
    releases.create(db, app.id, "pending", releases.Cold, uuid.v4())
  let assert Ok(built) = releases.update_status(db, release.id, releases.Built)
  built
}
