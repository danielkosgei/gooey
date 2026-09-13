//// End-to-end test for `build/orchestrate.build_and_publish`, against
//// the real pipeline: a real Docker sandbox running a real `gleam
//// export erlang-shipment`, a real Garage instance for storage, and a
//// real Postgres for the `Release` row - no mocks anywhere in this
//// chain, deliberately (this task's own brief: "prove it actually
//// works"). Needs the full local dev stack running - `docker compose
//// up -d` (postgres + garage), `scripts/init-garage.sh` once, and
//// `docker build -t gooey-build-sandbox:latest -f
//// build-sandbox/Dockerfile build-sandbox/` - see the root README.
//// Fails loudly rather than skipping if any of that isn't there,
//// matching `persistence/test_support.gleam`'s own convention for
//// `DATABASE_URL`.
////
//// The fixture at `build-sandbox/fixtures/sample_multi_module_app` is
//// deliberately not hello-world: real cross-module imports and a real
//// Hex dependency with its own FFI (`simplifile`) - see that
//// directory's own `gleam.toml` comment for why a single-file app
//// wouldn't catch what this needs to catch.

import control_plane/build/artifact_storage
import control_plane/build/orchestrate
import control_plane/build/project
import control_plane/build/shell
import control_plane/build/tar_ffi
import control_plane/persistence/applications
import control_plane/persistence/db
import control_plane/persistence/organizations
import control_plane/persistence/projects
import control_plane/persistence/releases
import gleam/erlang/process
import gleam/option.{None, Some}
import gleam/string
import pog
import simplifile
import youid/uuid

const fixture_dir = "build-sandbox/fixtures/sample_multi_module_app"

/// Erlang/OTP only, no Gleam or rebar3 - exactly what a real
/// erlang-shipment promises to run on. Not the same image
/// `build-sandbox/Dockerfile` builds from (that one also has the
/// gleam/rebar3 toolchain, which would defeat the point of this
/// specific check).
const clean_runtime_image = "erlang:29-slim"

pub fn build_and_publish_produces_a_runnable_shipment_test() {
  // Deliberately not `persistence/test_support.with_db`: that helper
  // wraps the whole test body in one transaction, rolled back at the
  // end - fine for fast persistence-only tests, but a real Docker
  // build takes long enough (tens of seconds) to hold that transaction
  // open past Postgres' own idle/query timeout, which is exactly what
  // happened the first time this test used it (a real
  // `TransactionQueryError(QueryTimeout)`, not guessed). A plain
  // connection matches how `orchestrate.build_and_publish` is actually
  // used in production anyway: each of its calls is its own pooled
  // round-trip, not one long-lived transaction. Test rows are left
  // behind in the local dev database rather than cleaned up - an
  // acceptable trade for a test that's meant to be run occasionally,
  // not in a tight loop, and `organizations`/`projects`/`applications`
  // don't have delete functions to clean up with anyway; a fresh org
  // name per run (via `uuid.v4_string()`) avoids ever colliding with a
  // previous run's leftover row.
  let pool_name = process.new_name("orchestrate_test_db")
  let assert Ok(db) = db.connect(pool_name)
    as "could not connect to the test database - is `docker compose up -d` running?"

  let assert Ok(storage) = artifact_storage.config_from_env()
    as "GOOEY_STORAGE_* env vars not set - see scripts/init-garage.sh and the root README"

  let app = test_application(db)
  use project_dir <- with_temp_copy_of(fixture_dir)
  let assert Ok(descriptor) = project.validate(project_dir)

  let assert Ok(release) =
    orchestrate.build_and_publish(
      db:,
      storage:,
      descriptor:,
      app_id: app.id,
      strategy: releases.Cold,
      created_by: uuid.v4(),
    )

  assert release.status == releases.Built
  assert release.artifact_ref != releases.pending_artifact_ref
  let assert Some(_log_ref) = release.build_log_ref

  // The actual proof this task's brief asks for: fetch the artifact
  // back from storage, extract it, and run it inside a container that
  // has *only* the Erlang runtime - no Gleam, no rebar3 - which is
  // exactly what a real deploy target looks like and exactly what
  // makes erlang-shipment the right format for one.
  use extract_dir <- with_downloaded_and_extracted(
    storage,
    release.artifact_ref,
  )

  let assert Ok(result) =
    shell.run(
      command: "docker",
      args: [
        "run",
        "--rm",
        "-v",
        extract_dir <> ":/shipment",
        "-w",
        "/shipment",
        clean_runtime_image,
        "sh",
        "entrypoint.sh",
        "run",
      ],
      cwd: None,
      env: [],
      timeout_ms: Some(60_000),
    )

  assert result.exit_code == 0
  assert string.contains(
    result.output,
    "Hello, Gooey! This is a multi-module erlang-shipment build.",
  )
  assert string.contains(result.output, "1. Verify erlang-shipment boots")
  assert string.contains(result.output, "2. Confirm multi-module linking works")
  assert string.contains(result.output, "cwd: /shipment")
}

fn test_application(db: pog.Connection) -> applications.Application {
  let suffix = uuid.v4_string()
  let assert Ok(org) =
    organizations.create(db, "orchestrate-test-org-" <> suffix, uuid.v4())
  let assert Ok(project) =
    projects.create(db, org.id, "orchestrate-test-project-" <> suffix)
  let assert Ok(app) =
    applications.create(
      db,
      project.id,
      "orchestrate-test-app-" <> suffix,
      "https://example.com/orchestrate-test",
      "",
    )
  app
}

fn with_downloaded_and_extracted(
  storage: artifact_storage.StorageConfig,
  key: String,
  run: fn(String) -> a,
) -> a {
  let download_path =
    "/tmp/gooey-orchestrate-test-artifact-" <> uuid.v4_string()
  let assert Ok(Nil) =
    artifact_storage.download(storage, key:, local_path: download_path)
  let assert Ok(downloaded_bytes) = simplifile.read_bits(download_path)
  let assert Ok(Nil) = simplifile.delete(download_path)

  let extract_dir = "/tmp/gooey-orchestrate-test-extracted-" <> uuid.v4_string()
  let assert Ok(Nil) = simplifile.create_directory_all(extract_dir)
  let assert Ok(Nil) = tar_ffi.extract(downloaded_bytes, extract_dir)

  let result = run(extract_dir)
  let assert Ok(Nil) = simplifile.delete(extract_dir)
  result
}

/// `/tmp`, not a directory relative to the project root: this gets
/// bind-mounted into a Docker container (see `build/sandbox.gleam`),
/// and on this repo's Windows dev setup, the project root resolves
/// through a WSL2 DrvFs-mounted Windows drive (`/mnt/c/...`) - bind-
/// mounting a path through that translation layer was unreliable in
/// practice (real, reproducible ENOENT failures cascading into
/// unrelated concurrently-running tests, not guessed), where a native
/// filesystem path isn't. A no-op distinction in CI (plain Linux, no
/// DrvFs involved).
fn with_temp_copy_of(source_dir: String, run: fn(String) -> a) -> a {
  let dest = "/tmp/gooey-orchestrate-test-project-" <> uuid.v4_string()
  let assert Ok(Nil) = simplifile.copy_directory(source_dir, dest)
  let result = run(dest)
  let assert Ok(Nil) = simplifile.delete(dest)
  result
}
