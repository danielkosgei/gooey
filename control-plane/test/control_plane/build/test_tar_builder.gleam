//// Test-only: builds real tar-archive bytes via erl_tar's own create/3
//// (see test_tar_ffi.erl), so ingest_test.gleam's end-to-end tests
//// exercise genuine tar data through the real FFI path rather than
//// anything hand-rolled. Can't build symlink entries this way - erl_tar
//// only ever stores *real* filesystem symlinks, no synthetic-entry
//// option exists - so symlink rejection is covered directly at the
//// `ingest.validate_entries` level instead, which needs no tar bytes at
//// all.

@external(erlang, "test_tar_ffi", "create")
pub fn create(entries: List(#(String, BitArray))) -> Result(BitArray, String)
