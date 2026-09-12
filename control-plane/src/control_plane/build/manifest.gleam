//// Parses a `gleam.toml` manifest into a typed record.
////
//// Deliberately scoped to `gleam.toml` only, not `manifest.toml` (Gleam's
//// *resolved lockfile* - a different file with a different job: it
//// records exact versions Hex resolution picked, where `gleam.toml`
//// records the constraints a human wrote). Dependency *resolution*
//// against Hex is entirely out of scope here too - that's "Implement Hex
//// dependency caching layer"'s job. This only captures what's written in
//// `gleam.toml` as data, without interpreting version-constraint syntax
//// (Gleam's isn't plain semver - e.g. `">= 1.0.0 and < 2.0.0"`) or
//// resolving path/git dependencies.

import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import tom.{type Toml}

pub type Target {
  Erlang
  JavaScript
}

/// A single dependency's requirement, exactly as shaped in `gleam.toml` -
/// not interpreted or validated beyond recognising which of these shapes
/// it is. A `javascript`-target project's dependencies are shaped
/// identically to an `erlang`-target one's (this isn't a target-specific
/// concern - it's the same `[dependencies]`/`[dev_dependencies]` table
/// format either way, only the compiled *output* differs, which is
/// downstream of this module entirely).
pub type Requirement {
  Version(constraint: String)
  Path(path: String)
  Git(url: String, ref: Option(String))
  /// Some other TOML shape under a dependency key. Kept rather than
  /// rejected outright: an unusual dependency entry isn't reason enough to
  /// fail ingesting the whole project - whatever eventually tries to
  /// resolve it can reject it then, with more context than this module
  /// has.
  Unrecognised
}

pub type Manifest {
  Manifest(
    name: String,
    version: Option(String),
    target: Target,
    gleam_version: Option(String),
    dependencies: Dict(String, Requirement),
    dev_dependencies: Dict(String, Requirement),
  )
}

pub type ManifestError {
  InvalidToml(reason: String)
  /// Covers both "the field is absent" and "the field is present but not
  /// a string" - both mean the manifest doesn't have a usable value for
  /// it, which is what callers actually care about.
  MissingField(field: String)
  UnsupportedTarget(value: String)
}

pub fn parse(content: String) -> Result(Manifest, List(ManifestError)) {
  case tom.parse(content) {
    Error(err) -> Error([InvalidToml(describe_parse_error(err))])
    Ok(doc) -> from_toml(doc)
  }
}

fn from_toml(doc: Dict(String, Toml)) -> Result(Manifest, List(ManifestError)) {
  let name_errors = case tom.get_string(doc, ["name"]) {
    Ok(_) -> []
    Error(_) -> [MissingField("name")]
  }
  let target_errors = case get_target(doc) {
    Ok(_) -> []
    Error(e) -> [e]
  }

  case list.append(name_errors, target_errors) {
    [] -> {
      let assert Ok(name) = tom.get_string(doc, ["name"])
      let assert Ok(target) = get_target(doc)
      let version = case tom.get_string(doc, ["version"]) {
        Ok(v) -> Some(v)
        Error(_) -> None
      }
      let gleam_version = case tom.get_string(doc, ["gleam"]) {
        Ok(v) -> Some(v)
        Error(_) -> None
      }
      Ok(Manifest(
        name:,
        version:,
        target:,
        gleam_version:,
        dependencies: extract_requirements(doc, "dependencies"),
        dev_dependencies: extract_requirements(doc, "dev_dependencies"),
      ))
    }
    errors -> Error(errors)
  }
}

/// `target` defaults to `erlang` when absent, matching Gleam's own
/// default - only an explicit, unrecognised value is an error.
fn get_target(doc: Dict(String, Toml)) -> Result(Target, ManifestError) {
  case tom.get_string(doc, ["target"]) {
    Ok("erlang") -> Ok(Erlang)
    Ok("javascript") -> Ok(JavaScript)
    Ok(other) -> Error(UnsupportedTarget(other))
    Error(tom.NotFound(_)) -> Ok(Erlang)
    Error(tom.WrongType(_, _, _)) -> Error(UnsupportedTarget("<non-string>"))
  }
}

fn extract_requirements(
  doc: Dict(String, Toml),
  table_key: String,
) -> Dict(String, Requirement) {
  case tom.get_table(doc, [table_key]) {
    Error(_) -> dict.new()
    Ok(table) ->
      dict.map_values(table, fn(_name, value) { requirement_from_toml(value) })
  }
}

fn requirement_from_toml(value: Toml) -> Requirement {
  case value {
    tom.String(s) -> Version(s)
    tom.Table(fields) | tom.InlineTable(fields) -> table_requirement(fields)
    _ -> Unrecognised
  }
}

fn table_requirement(fields: Dict(String, Toml)) -> Requirement {
  case dict.get(fields, "path") {
    Ok(tom.String(path)) -> Path(path)
    _ ->
      case dict.get(fields, "git") {
        Ok(tom.String(url)) -> Git(url, git_ref(fields))
        _ -> Unrecognised
      }
  }
}

fn git_ref(fields: Dict(String, Toml)) -> Option(String) {
  case dict.get(fields, "ref") {
    Ok(tom.String(r)) -> Some(r)
    _ -> None
  }
}

fn describe_parse_error(error: tom.ParseError) -> String {
  case error {
    tom.Unexpected(got:, expected:) ->
      "unexpected " <> got <> ", expected " <> expected
    tom.KeyAlreadyInUse(key:) -> "key already in use: " <> string.join(key, ".")
  }
}
