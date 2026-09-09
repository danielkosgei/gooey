import control_plane/persistence/error
import control_plane/persistence/ids
import control_plane/persistence/organizations
import control_plane/persistence/projects
import control_plane/persistence/test_support.{with_db}
import gleam/list
import youid/uuid

pub fn create_and_get_by_id_test() {
  use db <- with_db()

  let assert Ok(org) = organizations.create(db, "Acme", uuid.v4())
  let assert Ok(created) = projects.create(db, org.id, "Website")
  assert created.org_id == org.id
  assert created.name == "Website"

  let assert Ok(fetched) = projects.get_by_id(db, created.id)
  assert fetched.id == created.id
}

pub fn list_for_org_test() {
  use db <- with_db()

  let assert Ok(org) = organizations.create(db, "Acme", uuid.v4())
  let assert Ok(other_org) = organizations.create(db, "Other Co", uuid.v4())
  let assert Ok(_) = projects.create(db, org.id, "Website")
  let assert Ok(_) = projects.create(db, org.id, "API")
  let assert Ok(_) = projects.create(db, other_org.id, "Unrelated")

  let assert Ok(projects_for_org) = projects.list_for_org(db, org.id)
  assert list.length(projects_for_org) == 2
}

pub fn rename_test() {
  use db <- with_db()

  let assert Ok(org) = organizations.create(db, "Acme", uuid.v4())
  let assert Ok(created) = projects.create(db, org.id, "Website")
  let assert Ok(renamed) = projects.rename(db, created.id, "Marketing Site")
  assert renamed.name == "Marketing Site"
}

pub fn create_duplicate_name_in_same_org_is_a_unique_violation_test() {
  use db <- with_db()

  let assert Ok(org) = organizations.create(db, "Acme", uuid.v4())
  let assert Ok(_) = projects.create(db, org.id, "Website")
  let assert Error(error.UniqueViolation(constraint)) =
    projects.create(db, org.id, "Website")
  assert constraint == "projects_org_id_name_key"
}

pub fn same_name_in_different_orgs_is_allowed_test() {
  use db <- with_db()

  let assert Ok(org) = organizations.create(db, "Acme", uuid.v4())
  let assert Ok(other_org) = organizations.create(db, "Other Co", uuid.v4())
  let assert Ok(_) = projects.create(db, org.id, "Website")
  let assert Ok(_) = projects.create(db, other_org.id, "Website")
  Nil
}

pub fn create_with_nonexistent_org_is_a_foreign_key_violation_test() {
  use db <- with_db()

  let nonexistent_org = ids.OrgId(uuid.v4())
  let assert Error(error.ForeignKeyViolation(constraint)) =
    projects.create(db, nonexistent_org, "Website")
  assert constraint == "projects_org_id_fkey"
}
