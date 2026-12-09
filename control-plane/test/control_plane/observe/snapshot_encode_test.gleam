//// The snapshot JSON the store keeps and the API returns: it must read back
//// to exactly the snapshot it came from.

import control_plane/observe/fixtures
import control_plane/observe/snapshot
import control_plane/observe/snapshot_encode
import gleam/json
import gleam/list
import gleam/string

@external(erlang, "observe_test_ffi", "real_batch")
fn real_batch() -> String

pub fn every_snapshot_from_a_real_node_reads_back_unchanged_test() {
  let assert Ok(batch) = snapshot.decode_batch(real_batch())
  assert batch.snapshots != []
  list.each(batch.snapshots, fn(snap) {
    let text = json.to_string(snapshot_encode.encode(snap))
    assert snapshot.decode(text) == Ok(snap)
  })
}

pub fn absent_optional_fields_are_written_as_null_test() {
  let snap = fixtures.snap(3, 1_700_000_000_000)
  let text = json.to_string(snapshot_encode.encode(snap))
  // The first sample has no reduction delta, and this one has no tree.
  assert string.contains(text, "\"delta\":null")
  assert string.contains(text, "\"tree\":null")
  assert snapshot.decode(text) == Ok(snap)
}
