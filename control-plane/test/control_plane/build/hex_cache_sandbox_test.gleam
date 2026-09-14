//// Proves `hex_cache.cached_sandbox_run`'s three explicit requirements
//// from this task's own brief against the real pipeline - a real
//// Docker sandbox, not mocked:
////
////   1. A cache hit is measurably faster (this task's own bar: at
////      least 50% faster than a cold build) - not just "skips some
////      steps" asserted by inspection.
////   2. A cache hit produces byte-identical output to a cold build -
////      "correctness, not just speed... silent staleness would be
////      worse than no cache."
////   3. A changed `gleam.toml` correctly misses the cache and forces
////      a real rebuild - "as important as the hit path."
////
//// Needs the same local dev stack as `orchestrate_test.gleam`
//// (`docker compose up -d`, the build-sandbox image built) - see that
//// test's own module doc and the root README. Fails loudly rather
//// than skipping if the sandbox image isn't there, matching this
//// suite's established convention.
////
//// If the checksum assertion below fails with every `.beam` file
//// differing: don't assume a regression before reading
//// `docs/build-orchestration.md`'s "Dependency caching" section,
//// "On an occasional checksum-mismatch failure" - a real, reproduced-
//// once local failure was investigated at length (real Linux/Docker
//// runs, `beam_lib` inspection of embedded debug info) and traced to
//// transient heavy host load, not a pipeline defect; re-run on a
//// quieter host before digging further.

import control_plane/build/hex_cache
import filepath
import gleam/bit_array
import gleam/crypto
import gleam/int
import gleam/list
import gleam/result
import gleam/string
import gleam/time/duration
import gleam/time/timestamp
import simplifile
import youid/uuid

const fixture_dir = "build-sandbox/fixtures/sample_multi_module_app"

const build_timeout_ms = 120_000

pub fn cache_hit_is_faster_correct_and_invalidates_on_change_test() {
  use cache_root <- with_temp_cache_root()

  // --- 1. Cold build: empty cache, must be a real sandboxed build. ---
  use cold_project_dir <- with_temp_copy_of(fixture_dir)
  let cold_start = timestamp.system_time()
  let assert Ok(cold_outcome) =
    hex_cache.cached_sandbox_run(
      project_dir: cold_project_dir,
      cache_root: cache_root,
      timeout_ms: build_timeout_ms,
    )
  let cold_ms = elapsed_ms(since: cold_start)
  assert !string.contains(cold_outcome.log, "build cache hit")
  let cold_checksums = shipment_checksums(cold_outcome.shipment_dir)

  // --- 2. Warm build: fresh checkout (new temp dir, new extraction -
  // matching what a real rebuild looks like), same cache. Must hit
  // the artifacts cache and skip the sandbox entirely. ---
  use warm_project_dir <- with_temp_copy_of(fixture_dir)
  let warm_start = timestamp.system_time()
  let assert Ok(warm_outcome) =
    hex_cache.cached_sandbox_run(
      project_dir: warm_project_dir,
      cache_root: cache_root,
      timeout_ms: build_timeout_ms,
    )
  let warm_ms = elapsed_ms(since: warm_start)
  assert string.contains(warm_outcome.log, "build cache hit")

  // This task's own explicit bar.
  assert warm_ms * 2 <= cold_ms
    as {
      "expected warm build ("
      <> int.to_string(warm_ms)
      <> "ms) to be at least 50% faster than cold ("
      <> int.to_string(cold_ms)
      <> "ms)"
    }

  // Correctness, not just speed: byte-identical output.
  let warm_checksums = shipment_checksums(warm_outcome.shipment_dir)
  assert cold_checksums == warm_checksums

  // --- 3. A changed gleam.toml must NOT hit the (now-stale-for-this-
  // key) artifacts cache - correct invalidation, not silent staleness. ---
  use changed_project_dir <- with_temp_copy_of(fixture_dir)
  let assert Ok(original_toml) =
    simplifile.read(filepath.join(changed_project_dir, "gleam.toml"))
  let assert Ok(Nil) =
    simplifile.write(
      filepath.join(changed_project_dir, "gleam.toml"),
      original_toml <> "\n# cache-invalidation-test marker\n",
    )
  let assert Ok(changed_outcome) =
    hex_cache.cached_sandbox_run(
      project_dir: changed_project_dir,
      cache_root: cache_root,
      timeout_ms: build_timeout_ms,
    )
  assert !string.contains(changed_outcome.log, "build cache hit")
}

pub fn compute_key_disables_artifacts_layer_without_a_known_toolchain_test() {
  // A failed `sandbox.image_id()` lookup (e.g. the image was never
  // built) must disable the artifacts layer rather than risk serving
  // a build against an unverifiable toolchain - see
  // `hex_cache.compute_key`'s own doc comment.
  use root <- with_temp_copy_of(fixture_dir)
  let assert Ok(key_a) = hex_cache.compute_key(root, Error(Nil))
  let assert Ok(key_b) = hex_cache.compute_key(root, Error(Nil))
  assert key_a.artifacts != key_b.artifacts
}

fn elapsed_ms(since start: timestamp.Timestamp) -> Int {
  timestamp.difference(start, timestamp.system_time())
  |> duration.to_milliseconds
}

fn shipment_checksums(shipment_dir: String) -> List(#(String, String)) {
  let assert Ok(relative_paths) = list_files_recursive(shipment_dir, "")
  relative_paths
  |> list.sort(by: string.compare)
  |> list.map(fn(relative_path) {
    let assert Ok(bytes) =
      simplifile.read_bits(filepath.join(shipment_dir, relative_path))
    #(relative_path, sha256_hex(bytes))
  })
}

fn list_files_recursive(
  dir: String,
  prefix: String,
) -> Result(List(String), simplifile.FileError) {
  use entries <- result.try(simplifile.read_directory(dir))
  list.try_fold(entries, [], fn(acc, entry) {
    let full_path = filepath.join(dir, entry)
    let relative = case prefix {
      "" -> entry
      _ -> prefix <> "/" <> entry
    }
    use is_dir <- result.try(simplifile.is_directory(full_path))
    case is_dir {
      True -> {
        use nested <- result.try(list_files_recursive(full_path, relative))
        Ok(list.append(acc, nested))
      }
      False -> Ok(list.append(acc, [relative]))
    }
  })
}

fn sha256_hex(bytes: BitArray) -> String {
  crypto.hash(crypto.Sha256, bytes)
  |> bit_array.base16_encode
  |> string.lowercase
}

fn with_temp_cache_root(run: fn(hex_cache.CacheRoot) -> a) -> a {
  let dir = "/tmp/gooey-hex-cache-sandbox-test-" <> uuid.v4_string()
  let assert Ok(Nil) = simplifile.create_directory_all(dir)
  let result = run(hex_cache.CacheRoot(dir))
  let assert Ok(Nil) = simplifile.delete(dir)
  result
}

/// `/tmp`, not a directory relative to the project root - same
/// DrvFs/Docker-bind-mount reasoning as `orchestrate_test.gleam`'s own
/// `with_temp_copy_of`.
fn with_temp_copy_of(source_dir: String, run: fn(String) -> a) -> a {
  let dest = "/tmp/gooey-hex-cache-sandbox-test-project-" <> uuid.v4_string()
  let assert Ok(Nil) = simplifile.copy_directory(source_dir, dest)
  let result = run(dest)
  let assert Ok(Nil) = simplifile.delete(dest)
  result
}
