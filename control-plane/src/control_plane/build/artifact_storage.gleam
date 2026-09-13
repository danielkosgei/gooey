//// S3-compatible object storage for build artifacts and logs, via the
//// `mc` (MinIO Client) CLI rather than a hand-rolled SigV4 HTTP
//// client: `mc` already speaks S3 against any compatible endpoint (an
//// endpoint is just a named alias to it - real S3, MinIO, Garage, ...
//// this repo's local dev stack runs Garage, see docker-compose.yml),
//// and reimplementing request signing in Gleam would be a lot of
//// security-sensitive code to get right for no benefit over a well-
//// established, widely-used tool. `shell.run` (this module's only
//// dependency on the outside world) is what actually spawns it.
////
//// Deliberately generic over *what* gets stored - this module doesn't
//// know about erlang-shipment tarballs specifically, only "bytes in,
//// bytes out, by key." See `build/orchestrate.gleam` for the
//// content-hash-based key naming and what gets uploaded when.

import control_plane/build/shell
import envoy
import gleam/option.{None, Some}
import gleam/result
import gleam/string

/// `mc` operations against a reachable, correctly-configured endpoint
/// finish in seconds even for large artifacts - this is a ceiling
/// against a hung network/endpoint, not a realistic transfer-time
/// budget.
const operation_timeout_ms = 300_000

pub type StorageConfig {
  /// `endpoint` includes scheme (`http://` for local MinIO,
  /// `https://` for real S3-compatible endpoints) and host:port, no
  /// trailing slash - e.g. `http://localhost:9000`.
  StorageConfig(
    endpoint: String,
    access_key: String,
    secret_key: String,
    bucket: String,
  )
}

pub type ConfigError {
  MissingEnvVar(name: String)
}

/// Reads `GOOEY_STORAGE_{ENDPOINT,ACCESS_KEY,SECRET_KEY,BUCKET}` -
/// exactly the variable names `scripts/init-garage.sh` writes to
/// `.garage-credentials` for local dev (see that script and the root
/// README), matching `persistence/db.gleam`'s `config_from_env` for
/// `DATABASE_URL`: fail loudly and specifically on a missing variable
/// rather than defaulting to something that looks like it works.
pub fn config_from_env() -> Result(StorageConfig, ConfigError) {
  use endpoint <- result.try(require_env("GOOEY_STORAGE_ENDPOINT"))
  use access_key <- result.try(require_env("GOOEY_STORAGE_ACCESS_KEY"))
  use secret_key <- result.try(require_env("GOOEY_STORAGE_SECRET_KEY"))
  use bucket <- result.try(require_env("GOOEY_STORAGE_BUCKET"))
  Ok(StorageConfig(endpoint:, access_key:, secret_key:, bucket:))
}

fn require_env(name: String) -> Result(String, ConfigError) {
  envoy.get(name) |> result.replace_error(MissingEnvVar(name))
}

pub type StorageError {
  /// `mc` itself isn't on PATH - nothing was attempted.
  ClientNotFound
  /// `mc` ran but exited non-zero; `output` is its combined
  /// stdout/stderr, for the caller to store as a build/upload log or
  /// surface directly.
  CommandFailed(exit_code: Int, output: String)
  /// `mc` didn't finish within `operation_timeout_ms` - most likely an
  /// unreachable endpoint.
  StorageTimedOut
}

/// Uploads the file at `local_path` to `key` in the configured bucket.
/// Idempotent from the caller's point of view: re-uploading the same
/// key overwrites it, which is fine here since every key this module
/// is ever asked to write is content-hash-derived (see
/// `orchestrate.gleam`) - two uploads to the same key only happen when
/// the content actually is identical.
pub fn upload(
  config: StorageConfig,
  local_path local_path: String,
  key key: String,
) -> Result(Nil, StorageError) {
  mc(config, ["cp", local_path, mc_path(config, key)])
}

/// Downloads `key` to `local_path` - used by the round-trip
/// verification step (fetch what was just uploaded, check its
/// checksum still matches) as well as anywhere the artifact itself
/// needs pulling back down (e.g. onto a deploy target).
pub fn download(
  config: StorageConfig,
  key key: String,
  local_path local_path: String,
) -> Result(Nil, StorageError) {
  mc(config, ["cp", mc_path(config, key), local_path])
}

/// True if `key` exists in the bucket at all - `mc stat` exits
/// non-zero for a missing object, which this treats as `False` rather
/// than a `StorageError`, since "not there" is an expected outcome for
/// a stat check, not a failure of the check itself. Any other kind of
/// failure (bad credentials, unreachable endpoint, ...) still surfaces
/// as `Error`.
pub fn exists(
  config: StorageConfig,
  key key: String,
) -> Result(Bool, StorageError) {
  case mc(config, ["stat", mc_path(config, key)]) {
    Ok(_) -> Ok(True)
    Error(CommandFailed(_, _)) -> Ok(False)
    Error(other) -> Error(other)
  }
}

fn mc_path(config: StorageConfig, key: String) -> String {
  alias_name(config) <> "/" <> config.bucket <> "/" <> key
}

/// `mc`'s own alias mechanism needs a name to refer to an endpoint by -
/// derived from the endpoint itself (rather than a fixed constant) so
/// concurrent builds against different `StorageConfig`s (e.g. tests
/// against a throwaway bucket vs. the real one) don't clobber each
/// other's alias.
fn alias_name(config: StorageConfig) -> String {
  let sanitised =
    config.endpoint
    |> string.replace(each: ":", with: "_")
    |> string.replace(each: "/", with: "_")
    |> string.replace(each: ".", with: "_")
  "gooey_" <> sanitised
}

fn mc(config: StorageConfig, args: List(String)) -> Result(Nil, StorageError) {
  use _ <- result.try(ensure_alias(config))
  case run_mc(args) {
    Ok(shell.CommandResult(0, _)) -> Ok(Nil)
    Ok(shell.CommandResult(code, output)) -> Error(CommandFailed(code, output))
    Error(shell.ExecutableNotFound(_)) -> Error(ClientNotFound)
    Error(shell.TimedOut(_)) -> Error(StorageTimedOut)
  }
}

/// `mc` needs an endpoint registered as a named alias before any
/// operation against it - `mc alias set` is itself idempotent (it just
/// overwrites the alias's stored config), so calling this before every
/// operation is simpler than tracking whether it's "already been set"
/// across calls, at the cost of one extra process spawn per operation.
fn ensure_alias(config: StorageConfig) -> Result(Nil, StorageError) {
  let args = [
    "alias",
    "set",
    alias_name(config),
    config.endpoint,
    config.access_key,
    config.secret_key,
  ]
  case run_mc(args) {
    Ok(shell.CommandResult(0, _)) -> Ok(Nil)
    Ok(shell.CommandResult(code, output)) -> Error(CommandFailed(code, output))
    Error(shell.ExecutableNotFound(_)) -> Error(ClientNotFound)
    Error(shell.TimedOut(_)) -> Error(StorageTimedOut)
  }
}

fn run_mc(
  args: List(String),
) -> Result(shell.CommandResult, shell.CommandError) {
  shell.run(
    command: "mc",
    args:,
    cwd: None,
    env: [],
    timeout_ms: Some(operation_timeout_ms),
  )
}
