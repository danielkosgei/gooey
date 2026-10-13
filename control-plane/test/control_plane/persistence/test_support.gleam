//// Shared test setup for the persistence layer.
////
//// Each test gets its own connection pool and runs its body inside a
//// transaction that is always rolled back at the end - regardless of
//// whether the body's assertions passed - so tests never leave rows
//// behind and can run in any order against the same database (started
//// via `docker compose up` per the root README) without a reset step
//// between them.
////
//// Calling `process.new_name` once per test is not the pattern
//// production code should use (see its own doc comment about dynamic
//// atom creation), but this test suite is small and short-lived enough
//// that it's not worth threading a single shared pool through every
//// test file.

import control_plane/persistence/db
import gleam/erlang/process
import gleam/string
import pog

/// Each test starts its own pool (see the module doc comment), and this
/// suite has enough tests running in one process that a default-sized
/// pool per test would exhaust Postgres' connection limit. One connection
/// per test's pool is plenty since each test only runs on it serially.
const test_pool_size = 1

pub fn with_db(run: fn(pog.Connection) -> Nil) -> Nil {
  let pool_name = process.new_name("persistence_test_db")
  let config = db.config_from_env(pool_name) |> pog.pool_size(test_pool_size)
  let assert Ok(#(conn, pool)) = db.start_stoppable(config)
    as "could not connect to the test database - is `docker compose up -d` running? See the root README."

  let result =
    pog.transaction(conn, fn(txn_conn) {
      run(txn_conn)
      // Always roll back: this is a test, not real data.
      Error(Nil)
    })

  // This test's pool is closed with it, not left open for the rest of the run.
  db.stop(pool)

  case result {
    Error(pog.TransactionRolledBack(Nil)) -> Nil
    Error(pog.TransactionQueryError(err)) ->
      panic as { "transaction query error: " <> string.inspect(err) }
    Ok(_) -> panic as "unreachable: the transaction callback always errors"
  }
}
