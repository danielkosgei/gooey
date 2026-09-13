import control_plane/build/hex_cache
import filepath
import gleam/option.{None, Some}
import simplifile
import youid/uuid

pub fn compute_key_is_stable_for_identical_input_test() {
  use root <- with_project_dir("name = \"a\"\n", None)
  let assert Ok(key_a) = hex_cache.compute_key(root, Ok("toolchain-1"))
  let assert Ok(key_b) = hex_cache.compute_key(root, Ok("toolchain-1"))
  assert key_a == key_b
}

pub fn compute_key_changes_when_gleam_toml_changes_test() {
  use root <- with_project_dir("name = \"a\"\n", None)
  let assert Ok(before) = hex_cache.compute_key(root, Ok("toolchain-1"))

  let assert Ok(Nil) =
    simplifile.write(filepath.join(root, "gleam.toml"), "name = \"b\"\n")
  let assert Ok(after) = hex_cache.compute_key(root, Ok("toolchain-1"))

  assert before.sources != after.sources
  assert before.artifacts != after.artifacts
}

pub fn compute_key_sources_layer_is_toolchain_independent_test() {
  use root <- with_project_dir("name = \"a\"\n", None)
  let assert Ok(key_a) = hex_cache.compute_key(root, Ok("toolchain-1"))
  let assert Ok(key_b) = hex_cache.compute_key(root, Ok("toolchain-2"))

  // Same declared deps, different toolchain: sources key must match
  // (fetched package source doesn't depend on the compiler), but
  // artifacts key must not (compiled .beam files do).
  assert key_a.sources == key_b.sources
  assert key_a.artifacts != key_b.artifacts
}

pub fn compute_key_incorporates_manifest_toml_when_present_test() {
  use root <- with_project_dir("name = \"a\"\n", None)
  let assert Ok(without_manifest) = hex_cache.compute_key(root, Ok("t"))

  let assert Ok(Nil) =
    simplifile.write(filepath.join(root, "manifest.toml"), "[[packages]]\n")
  let assert Ok(with_manifest) = hex_cache.compute_key(root, Ok("t"))

  assert without_manifest.sources != with_manifest.sources
}

pub fn compute_key_disables_artifacts_layer_without_a_known_toolchain_test() {
  use root <- with_project_dir("name = \"a\"\n", None)
  let assert Ok(key_a) = hex_cache.compute_key(root, Error(Nil))
  let assert Ok(key_b) = hex_cache.compute_key(root, Error(Nil))

  // Sources key is still deterministic even without a toolchain
  // identity - only the artifacts layer should be affected.
  assert key_a.sources == key_b.sources
  // Artifacts key is different every time (see compute_key's own doc
  // comment: unknown toolchain must never produce a key another build
  // could coincidentally collide with).
  assert key_a.artifacts != key_b.artifacts
}

pub fn store_then_restore_round_trips_directory_contents_test() {
  use cache_root <- with_cache_root()
  use source_dir <- with_temp_dir()
  let assert Ok(Nil) = simplifile.write(source_dir <> "/hello.txt", "world")
  let assert Ok(Nil) = simplifile.create_directory_all(source_dir <> "/nested")
  let assert Ok(Nil) =
    simplifile.write(source_dir <> "/nested/deep.txt", "deep")

  assert hex_cache.has_entry(cache_root, hex_cache.Sources, "key-1") == False
  let assert Ok(Nil) =
    hex_cache.store(cache_root, hex_cache.Sources, "key-1", source_dir)
  assert hex_cache.has_entry(cache_root, hex_cache.Sources, "key-1") == True

  use restore_dir <- with_temp_dir_path()
  let assert Ok(Nil) =
    hex_cache.restore(cache_root, hex_cache.Sources, "key-1", restore_dir)

  let assert Ok(hello) = simplifile.read(restore_dir <> "/hello.txt")
  assert hello == "world"
  let assert Ok(deep) = simplifile.read(restore_dir <> "/nested/deep.txt")
  assert deep == "deep"
}

pub fn store_is_keyed_independently_per_layer_test() {
  use cache_root <- with_cache_root()
  use source_dir <- with_temp_dir()
  let assert Ok(Nil) = simplifile.write(source_dir <> "/f.txt", "x")

  let assert Ok(Nil) =
    hex_cache.store(cache_root, hex_cache.Sources, "same-key", source_dir)
  let assert Ok(Nil) =
    hex_cache.store(cache_root, hex_cache.Artifacts, "same-key", source_dir)

  assert hex_cache.has_entry(cache_root, hex_cache.Sources, "same-key") == True
  assert hex_cache.has_entry(cache_root, hex_cache.Artifacts, "same-key")
    == True
  // Deleting one layer's entry must not affect the other's.
  let assert Ok(Nil) = simplifile.delete(cache_root.dir <> "/sources/same-key")
  assert hex_cache.has_entry(cache_root, hex_cache.Sources, "same-key") == False
  assert hex_cache.has_entry(cache_root, hex_cache.Artifacts, "same-key")
    == True
}

pub fn storing_over_an_existing_key_replaces_it_test() {
  use cache_root <- with_cache_root()
  use first_dir <- with_temp_dir()
  let assert Ok(Nil) = simplifile.write(first_dir <> "/f.txt", "first")
  use second_dir <- with_temp_dir()
  let assert Ok(Nil) = simplifile.write(second_dir <> "/f.txt", "second")

  let assert Ok(Nil) =
    hex_cache.store(cache_root, hex_cache.Sources, "k", first_dir)
  let assert Ok(Nil) =
    hex_cache.store(cache_root, hex_cache.Sources, "k", second_dir)

  use restore_dir <- with_temp_dir_path()
  let assert Ok(Nil) =
    hex_cache.restore(cache_root, hex_cache.Sources, "k", restore_dir)
  let assert Ok(content) = simplifile.read(restore_dir <> "/f.txt")
  assert content == "second"
}

pub fn restoring_a_missing_key_is_an_error_test() {
  use cache_root <- with_cache_root()
  use restore_dir <- with_temp_dir_path()
  let result =
    hex_cache.restore(
      cache_root,
      hex_cache.Sources,
      "never-stored",
      restore_dir,
    )
  assert result != Ok(Nil)
}

pub fn cache_root_from_env_falls_back_when_unset_test() {
  let hex_cache.CacheRoot(dir) = hex_cache.cache_root_from_env()
  assert dir != ""
}

fn with_cache_root(run: fn(hex_cache.CacheRoot) -> a) -> a {
  let dir = "/tmp/gooey-hex-cache-test-" <> uuid.v4_string()
  let assert Ok(Nil) = simplifile.create_directory_all(dir)
  let result = run(hex_cache.CacheRoot(dir))
  let assert Ok(Nil) = simplifile.delete(dir)
  result
}

fn with_temp_dir(run: fn(String) -> a) -> a {
  let dir = "/tmp/gooey-hex-cache-test-src-" <> uuid.v4_string()
  let assert Ok(Nil) = simplifile.create_directory_all(dir)
  let result = run(dir)
  let assert Ok(Nil) = simplifile.delete(dir)
  result
}

/// Like `with_temp_dir`, but doesn't pre-create the directory - for
/// `restore`'s own destination, which is expected to create it.
fn with_temp_dir_path(run: fn(String) -> a) -> a {
  let dir = "/tmp/gooey-hex-cache-test-dst-" <> uuid.v4_string()
  let result = run(dir)
  let _ = simplifile.delete(dir)
  result
}

fn with_project_dir(
  gleam_toml: String,
  manifest_toml: option.Option(String),
  run: fn(String) -> a,
) -> a {
  let dir = "/tmp/gooey-hex-cache-test-project-" <> uuid.v4_string()
  let assert Ok(Nil) = simplifile.create_directory_all(dir)
  let assert Ok(Nil) =
    simplifile.write(filepath.join(dir, "gleam.toml"), gleam_toml)
  case manifest_toml {
    Some(content) ->
      simplifile.write(filepath.join(dir, "manifest.toml"), content)
      |> fn(r) {
        let assert Ok(Nil) = r
        Nil
      }
    None -> Nil
  }
  let result = run(dir)
  let assert Ok(Nil) = simplifile.delete(dir)
  result
}
