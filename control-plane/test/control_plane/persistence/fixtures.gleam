//// Shared setup for tests that need a valid application/region to point
//// a foreign key at but aren't testing applications/regions themselves.

import control_plane/persistence/applications.{type Application}
import control_plane/persistence/organizations
import control_plane/persistence/projects
import control_plane/persistence/regions.{type Region}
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
