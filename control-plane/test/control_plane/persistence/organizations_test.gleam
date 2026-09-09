import control_plane/persistence/error
import control_plane/persistence/ids
import control_plane/persistence/organizations
import control_plane/persistence/test_support.{with_db}
import pog
import youid/uuid

pub fn create_and_get_by_id_test() {
  use db <- with_db()

  let owner = uuid.v4()
  let assert Ok(created) = organizations.create(db, "Acme", owner)
  assert created.name == "Acme"
  assert created.owner_user_id == owner

  let assert Ok(fetched) = organizations.get_by_id(db, created.id)
  assert fetched.id == created.id
  assert fetched.name == "Acme"
}

pub fn get_by_id_not_found_test() {
  use db <- with_db()

  let missing = ids.OrgId(uuid.v4())
  let assert Error(error.NotFound) = organizations.get_by_id(db, missing)
  Nil
}

pub fn rename_test() {
  use db <- with_db()

  let assert Ok(created) = organizations.create(db, "Acme", uuid.v4())
  let assert Ok(renamed) = organizations.rename(db, created.id, "Acme Corp")
  assert renamed.id == created.id
  assert renamed.name == "Acme Corp"

  let assert Ok(fetched) = organizations.get_by_id(db, created.id)
  assert fetched.name == "Acme Corp"
}

pub fn create_duplicate_name_is_a_unique_violation_test() {
  use db <- with_db()

  let assert Ok(_) = organizations.create(db, "Acme", uuid.v4())
  let assert Error(error.UniqueViolation(constraint)) =
    organizations.create(db, "Acme", uuid.v4())
  assert constraint == "organizations_name_key"
}

/// The typed `create` function can't even be called with a missing name -
/// `name: String` is required by the type system. To prove the *database*
/// itself enforces `not null` (not just the Gleam wrapper), this bypasses
/// the wrapper and runs a raw insert with an explicit `null`.
pub fn missing_name_is_a_not_null_violation_test() {
  use db <- with_db()

  let result =
    "insert into organizations (name, owner_user_id) values (null, $1)"
    |> pog.query
    |> pog.parameter(pog.text(uuid.to_string(uuid.v4())))
    |> pog.execute(db)

  let assert Error(query_error) = result
  let assert error.NotNullViolation(_) = error.from_query_error(query_error)
  Nil
}
