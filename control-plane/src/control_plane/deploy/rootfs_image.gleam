//// The rootfs image a release boots from: built from the release's
//// staged shipment (`rootfs_builder`), uploaded to artifact storage, and
//// recorded against the release (`persistence/release_images`).
////
//// Shared by `deploy.gleam` (a cold deploy builds its release's image;
//// `restart_instance` reuses the recorded one) and `hot_upgrade.gleam` (a
//// hot deploy builds the image of the release it upgrades *to*, before
//// touching any instance). Recording it is what keeps a restart from
//// undoing a hot upgrade: the instance's `release_id` names the upgraded
//// release, and this is where that release's image is found.

import control_plane/build/artifact_storage.{type StorageConfig}
import control_plane/deploy/rootfs_builder.{type Build}
import control_plane/persistence/ids.{type ReleaseId}
import control_plane/persistence/release_images
import gleam/bit_array
import gleam/crypto
import gleam/option.{type Option}
import gleam/result
import gleam/string
import pog
import simplifile
import youid/uuid

pub type ImageRef {
  ImageRef(source: String, sha256: String)
}

/// How images get built and where node-agent fetches them from - see
/// `deploy.Deps`'s `build_rootfs`/`rootfs_image_url` for why both are
/// injectable.
pub type Builder {
  Builder(
    storage: StorageConfig,
    build: Build,
    image_url: fn(StorageConfig, String) -> String,
  )
}

pub type ImageError {
  BuildFailed(rootfs_builder.BuildError)
  UploadFailed(reason: String)
  RecordFailed(reason: String)
}

/// The image recorded for `release_id`, if one has been built.
pub fn recorded(
  db: pog.Connection,
  release_id: ReleaseId,
) -> Result(Option(ImageRef), ImageError) {
  release_images.get(db, release_id)
  |> result.map(
    option.map(_, fn(image) {
      ImageRef(image.rootfs_source, image.rootfs_sha256)
    }),
  )
  |> result.map_error(fn(err) { RecordFailed(string.inspect(err)) })
}

/// Builds `release_id`'s image from `release_dir` (an erlang-shipment with
/// the guest agent already staged), uploads it, and records it as the
/// image that release boots from, replacing any earlier one.
pub fn build_and_record(
  db: pog.Connection,
  builder: Builder,
  release_id: ReleaseId,
  release_dir: String,
) -> Result(ImageRef, ImageError) {
  let rootfs_path = "/tmp/gooey-deploy-rootfs-" <> uuid.v4_string() <> ".ext4"
  let uploaded = {
    use Nil <- result.try(
      builder.build(release_dir, rootfs_path) |> result.map_error(BuildFailed),
    )
    use bytes <- result.try(
      simplifile.read_bits(rootfs_path)
      |> result.map_error(fn(err) {
        UploadFailed(simplifile.describe_error(err))
      }),
    )
    let sha256 = sha256_hex(bytes)
    let key =
      "images/rootfs/"
      <> ids.release_id_to_string(release_id)
      <> "-"
      <> string.slice(sha256, 0, 16)
      <> ".ext4"
    use Nil <- result.try(
      artifact_storage.upload(builder.storage, local_path: rootfs_path, key:)
      |> result.map_error(fn(err) { UploadFailed(storage_error_reason(err)) }),
    )
    Ok(ImageRef(builder.image_url(builder.storage, key), sha256))
  }
  let _ = simplifile.delete(rootfs_path)
  use image <- result.try(uploaded)
  release_images.record(db, release_id, image.source, image.sha256)
  |> result.map(fn(_) { image })
  |> result.map_error(fn(err) { RecordFailed(string.inspect(err)) })
}

fn storage_error_reason(error: artifact_storage.StorageError) -> String {
  case error {
    artifact_storage.ClientNotFound -> "mc (MinIO client) is not available"
    artifact_storage.CommandFailed(code, output) ->
      "mc exited " <> string.inspect(code) <> ": " <> output
    artifact_storage.StorageTimedOut -> "storage operation timed out"
  }
}

fn sha256_hex(bytes: BitArray) -> String {
  crypto.hash(crypto.Sha256, bytes)
  |> bit_array.base16_encode
  |> string.lowercase
}
