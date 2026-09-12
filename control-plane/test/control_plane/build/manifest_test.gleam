import control_plane/build/manifest.{
  Erlang, Git, InvalidToml, JavaScript, Manifest, MissingField, Path,
  UnsupportedTarget, Version,
}
import gleam/dict
import gleam/option.{None, Some}

pub fn full_manifest_parses_test() {
  let content =
    "
name = \"example_app\"
version = \"1.0.0\"
target = \"erlang\"
gleam = \">= 1.0.0 and < 2.0.0\"

[dependencies]
gleam_stdlib = \">= 1.0.0 and < 2.0.0\"

[dev_dependencies]
gleeunit = \">= 1.0.0 and < 2.0.0\"
"

  let assert Ok(parsed) = manifest.parse(content)
  assert parsed.name == "example_app"
  assert parsed.version == Some("1.0.0")
  assert parsed.target == Erlang
  assert parsed.gleam_version == Some(">= 1.0.0 and < 2.0.0")
  assert dict.get(parsed.dependencies, "gleam_stdlib")
    == Ok(Version(">= 1.0.0 and < 2.0.0"))
  assert dict.get(parsed.dev_dependencies, "gleeunit")
    == Ok(Version(">= 1.0.0 and < 2.0.0"))
}

pub fn minimal_manifest_defaults_target_to_erlang_test() {
  let assert Ok(parsed) = manifest.parse("name = \"tiny\"")
  assert parsed
    == Manifest(
      name: "tiny",
      version: None,
      target: Erlang,
      gleam_version: None,
      dependencies: dict.new(),
      dev_dependencies: dict.new(),
    )
}

pub fn javascript_target_is_recognised_test() {
  let assert Ok(parsed) =
    manifest.parse("name = \"tiny\"\ntarget = \"javascript\"")
  assert parsed.target == JavaScript
}

pub fn unsupported_target_is_rejected_test() {
  let result = manifest.parse("name = \"tiny\"\ntarget = \"python\"")
  assert result == Error([UnsupportedTarget("python")])
}

pub fn missing_name_is_rejected_test() {
  let result = manifest.parse("version = \"1.0.0\"")
  assert result == Error([MissingField("name")])
}

pub fn invalid_toml_syntax_is_rejected_test() {
  let assert Error([InvalidToml(_reason)]) =
    manifest.parse("name = \"broken\nnot valid [[[")
}

pub fn both_missing_name_and_bad_target_are_collected_test() {
  let result = manifest.parse("target = \"python\"")
  assert result == Error([MissingField("name"), UnsupportedTarget("python")])
}

pub fn path_dependency_is_recognised_test() {
  let content =
    "
name = \"tiny\"

[dependencies]
local_lib = { path = \"../local_lib\" }
"
  let assert Ok(parsed) = manifest.parse(content)
  assert dict.get(parsed.dependencies, "local_lib") == Ok(Path("../local_lib"))
}

pub fn git_dependency_with_ref_is_recognised_test() {
  let content =
    "
name = \"tiny\"

[dependencies]
some_lib = { git = \"https://example.com/some_lib.git\", ref = \"v1.0.0\" }
"
  let assert Ok(parsed) = manifest.parse(content)
  assert dict.get(parsed.dependencies, "some_lib")
    == Ok(Git("https://example.com/some_lib.git", Some("v1.0.0")))
}

pub fn git_dependency_without_ref_is_recognised_test() {
  let content =
    "
name = \"tiny\"

[dependencies]
some_lib = { git = \"https://example.com/some_lib.git\" }
"
  let assert Ok(parsed) = manifest.parse(content)
  assert dict.get(parsed.dependencies, "some_lib")
    == Ok(Git("https://example.com/some_lib.git", None))
}
