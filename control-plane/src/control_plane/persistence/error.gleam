//// Maps `pog`'s low-level `QueryError` into a typed error the rest of the
//// persistence layer (and its callers) can pattern-match on, so a
//// constraint violation surfaces as a `Result(_, PersistenceError)`
//// instead of a crash.

import gleam/int
import gleam/string
import pog

pub type PersistenceError {
  /// A `unique` constraint would have been violated (e.g. duplicate org
  /// name).
  UniqueViolation(constraint: String)
  /// A foreign key constraint would have been violated (e.g. a release
  /// pointing at an application that doesn't exist).
  ForeignKeyViolation(constraint: String)
  /// A `check` constraint would have been violated.
  CheckViolation(constraint: String)
  /// A `not null` constraint would have been violated.
  NotNullViolation(message: String)
  /// The row being looked up doesn't exist. This isn't a `pog.QueryError`
  /// at all - it's what a `get_*_by_id` wrapper returns when the query
  /// succeeds but returns zero rows.
  NotFound
  /// Anything else (timeouts, connection issues, decode failures, ...).
  Other(String)
}

pub fn from_query_error(error: pog.QueryError) -> PersistenceError {
  case error {
    pog.ConstraintViolated(constraint:, ..) -> classify_constraint(constraint)

    // Not-null violations don't populate Postgres' `constraint` field (no
    // named constraint is involved), so they come through as a plain
    // PostgresqlError with SQLSTATE 23502 instead of ConstraintViolated.
    pog.PostgresqlError(code: "23502", message:, ..) ->
      NotNullViolation(message)

    pog.PostgresqlError(code:, name:, message:) ->
      Other(name <> " (" <> code <> "): " <> message)

    pog.UnexpectedArgumentCount(expected:, got:) ->
      Other(
        "expected "
        <> int.to_string(expected)
        <> " query arguments, got "
        <> int.to_string(got),
      )

    pog.UnexpectedArgumentType(expected:, got:) ->
      Other("expected argument of type " <> expected <> ", got " <> got)

    pog.UnexpectedResultType(_) -> Other("could not decode result rows")

    pog.QueryTimeout -> Other("query timed out")

    pog.ConnectionUnavailable -> Other("no database connection available")
  }
}

// Postgres' default constraint-naming convention names foreign keys
// `<table>_<column>_fkey` and unique constraints/indexes
// `<table>_<column>_key`. This migration never overrides those default
// names (see priv/migrations), so the suffix is a reliable enough signal
// to classify the violation without needing the SQLSTATE code, which
// `pog.ConstraintViolated` doesn't carry.
fn classify_constraint(name: String) -> PersistenceError {
  case string.ends_with(name, "_fkey") {
    True -> ForeignKeyViolation(name)
    False ->
      case string.ends_with(name, "_key") {
        True -> UniqueViolation(name)
        False -> CheckViolation(name)
      }
  }
}
