import control_plane/build/manifest.{Erlang, MissingField, UnsupportedTarget}
import control_plane/build/project.{
  ManifestInvalid, MissingEntrypoint, MissingManifest, MissingSrcDir,
  ProjectDescriptor,
}

const fixtures_dir = "test/control_plane/build/fixtures"

pub fn valid_project_validates_test() {
  let assert Ok(ProjectDescriptor(manifest, root_dir)) =
    project.validate(fixtures_dir <> "/valid")
  assert manifest.name == "example_app"
  assert manifest.target == Erlang
  assert root_dir == fixtures_dir <> "/valid"
}

pub fn malformed_toml_is_rejected_test() {
  let assert Error([ManifestInvalid(_)]) =
    project.validate(fixtures_dir <> "/malformed_toml")
}

pub fn missing_required_field_is_rejected_test() {
  let result = project.validate(fixtures_dir <> "/missing_required_field")
  assert result == Error([ManifestInvalid(MissingField("name"))])
}

pub fn missing_manifest_is_rejected_test() {
  let result = project.validate(fixtures_dir <> "/missing_manifest")
  assert result == Error([MissingManifest])
}

pub fn missing_src_dir_is_rejected_test() {
  let result = project.validate(fixtures_dir <> "/missing_src")
  assert result == Error([MissingSrcDir])
}

pub fn entrypoint_mismatch_is_rejected_test() {
  let result = project.validate(fixtures_dir <> "/entrypoint_mismatch")
  assert result == Error([MissingEntrypoint("example_app.gleam")])
}

pub fn unsupported_target_is_rejected_test() {
  let result = project.validate(fixtures_dir <> "/unsupported_target")
  assert result == Error([ManifestInvalid(UnsupportedTarget("python"))])
}

pub fn nonexistent_root_dir_is_a_missing_manifest_test() {
  let result = project.validate(fixtures_dir <> "/does_not_exist_at_all")
  assert result == Error([MissingManifest])
}
