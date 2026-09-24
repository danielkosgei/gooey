//! Local cache for kernel/rootfs/erts images, content-addressed by
//! sha256.
//!
//! Real fetching (from wherever the control plane eventually publishes
//! images) depends on "Build minimal rootfs/kernel image pipeline for
//! BEAM releases" - still Backlog, so there's no real manifest/format to
//! integrate against yet. What this does implement: a generic
//! `file://`/`http://` fetch-and-verify-and-cache so that once that
//! pipeline exists and publishes over *some* URL, pointing this at it is
//! a config change, not new code. See docs/design.md.
//!
//! Content-addressing by sha256 is exactly what makes `ImageKind::Erts`
//! cheap to share: every deployed app's `VmConfig` points at the same
//! `erts_sha256` (the shared Erlang/OTP runtime is the same bytes
//! regardless of which app is deploying - see
//! image-pipeline/docs/design.md §2e), so `ensure_cached` fetches and
//! stores it exactly once per node no matter how many different apps
//! that node ends up running, the same way it already avoids refetching
//! an unchanged kernel/rootfs.
//!
//! No HTTPS: this agent's HTTP helpers (`crate::http`) don't do TLS, and
//! adding a TLS stack was judged out of scope for this task - noted as a
//! real gap, not silently skipped.

use crate::http;
use sha2::{Digest, Sha256};
use std::fmt;
use std::fs;
use std::io;
use std::net::TcpStream;
use std::path::{Path, PathBuf};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ImageKind {
    Kernel,
    Rootfs,
    /// The shared Erlang/OTP runtime drive (`erts-drive.ext4` - see
    /// image-pipeline/rootfs/build-erts-drive.sh) - attached to every VM
    /// as a second, read-only block device rather than baked into each
    /// deployment's own `Rootfs` image.
    Erts,
    /// A hot-upgrade package (`control_plane/hot_upgrade.package_upgrade`'s
    /// own output - `relup`/`release.rel`/every app's new `ebin/`,
    /// gzip-tarred) - fetched and verified the exact same
    /// content-addressed way as the boot-time images, then relayed to
    /// the guest agent over TCP rather than attached as a block device
    /// (see `hotupgrade.rs`'s own doc comment on why).
    HotUpgradePackage,
}

impl ImageKind {
    fn dir_name(self) -> &'static str {
        match self {
            ImageKind::Kernel => "kernel",
            ImageKind::Rootfs => "rootfs",
            ImageKind::Erts => "erts",
            ImageKind::HotUpgradePackage => "hot-upgrade-packages",
        }
    }
}

#[derive(Debug)]
pub enum CacheError {
    Io(io::Error),
    ChecksumMismatch { expected: String, actual: String },
    UnsupportedSource(String),
    FetchFailed { status: u16 },
}

impl fmt::Display for CacheError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            CacheError::Io(e) => write!(f, "I/O error: {e}"),
            CacheError::ChecksumMismatch { expected, actual } => write!(
                f,
                "checksum mismatch: expected {expected}, got {actual} - refusing to use a corrupted/tampered image"
            ),
            CacheError::UnsupportedSource(source) => {
                write!(
                    f,
                    "unsupported image source (need file:// or http://): {source}"
                )
            }
            CacheError::FetchFailed { status } => write!(f, "fetch failed with HTTP {status}"),
        }
    }
}

impl From<io::Error> for CacheError {
    fn from(e: io::Error) -> Self {
        CacheError::Io(e)
    }
}

#[derive(Clone)]
pub struct ImageCache {
    root: PathBuf,
}

impl ImageCache {
    pub fn new(root: impl Into<PathBuf>) -> Self {
        ImageCache { root: root.into() }
    }

    /// Where an image with this checksum would live, whether or not
    /// it's actually cached yet.
    pub fn path_for(&self, kind: ImageKind, sha256_hex: &str) -> PathBuf {
        self.root.join(kind.dir_name()).join(sha256_hex)
    }

    // Not called by `ensure_cached` (which checks this itself) or
    // production code yet - useful for a future orphan-cleanup sweep or
    // a status endpoint to check without fetching. Exercised directly by
    // this module's own tests.
    #[allow(dead_code)]
    pub fn is_cached(&self, kind: ImageKind, sha256_hex: &str) -> bool {
        self.path_for(kind, sha256_hex).is_file()
    }

    /// Returns the cached path, fetching from `source` first if it
    /// isn't already cached. Verifies the checksum of whatever was
    /// fetched (or already on disk, the first time it's referenced)
    /// before returning - a corrupted or tampered download is an error,
    /// never silently used.
    pub fn ensure_cached(
        &self,
        kind: ImageKind,
        source: &str,
        expected_sha256: &str,
    ) -> Result<PathBuf, CacheError> {
        let dest = self.path_for(kind, expected_sha256);
        if dest.is_file() {
            // Also covers images cached before they were stored
            // read-only.
            let _ = make_read_only(&dest);
            return Ok(dest);
        }

        let bytes = fetch(source)?;
        let actual = sha256_hex(&bytes);
        if actual != expected_sha256 {
            return Err(CacheError::ChecksumMismatch {
                expected: expected_sha256.to_string(),
                actual,
            });
        }

        let dir = self.root.join(kind.dir_name());
        fs::create_dir_all(&dir)?;
        // Write to a temp file and rename into place: a reader that
        // sees the final filename always sees complete, verified bytes,
        // even if another `ensure_cached` for the same image is racing
        // this one.
        let tmp = dir.join(format!("{expected_sha256}.tmp-{}", std::process::id()));
        fs::write(&tmp, &bytes)?;
        make_read_only(&tmp)?;
        fs::rename(&tmp, &dest)?;
        Ok(dest)
    }
}

/// Cached images are only ever read: a VM boots its own copy of the
/// rootfs (see vm_rootfs.rs) and attaches the erts drive read-only.
/// Read-only on disk too, so nothing can quietly change the bytes a
/// sha256 names.
fn make_read_only(path: &Path) -> io::Result<()> {
    use std::os::unix::fs::PermissionsExt;
    fs::set_permissions(path, fs::Permissions::from_mode(0o444))
}

fn fetch(source: &str) -> Result<Vec<u8>, CacheError> {
    if let Some(path) = source.strip_prefix("file://") {
        Ok(fs::read(Path::new(path))?)
    } else if source.starts_with("http://") {
        fetch_http(source)
    } else {
        Err(CacheError::UnsupportedSource(source.to_string()))
    }
}

fn fetch_http(url: &str) -> Result<Vec<u8>, CacheError> {
    let without_scheme = &url["http://".len()..];
    let (authority, path) = match without_scheme.split_once('/') {
        Some((authority, rest)) => (authority, format!("/{rest}")),
        None => (without_scheme, "/".to_string()),
    };
    let (host, port) = match authority.split_once(':') {
        Some((host, port)) => (host, port.parse().unwrap_or(80)),
        None => (authority, 80),
    };

    let mut stream = TcpStream::connect((host, port))?;
    http::write_request(&mut stream, "GET", &path, host, &[], b"")?;
    let response = http::read_response(&mut stream)?;
    if !response.is_success() {
        return Err(CacheError::FetchFailed {
            status: response.status,
        });
    }
    Ok(response.body)
}

fn sha256_hex(bytes: &[u8]) -> String {
    let mut hasher = Sha256::new();
    hasher.update(bytes);
    let digest = hasher.finalize();
    digest
        .iter()
        .fold(String::with_capacity(64), |mut acc, byte| {
            acc.push_str(&format!("{byte:02x}"));
            acc
        })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write as _;
    use std::net::TcpListener;
    use std::thread;

    fn temp_dir(label: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "image-cache-test-{label}-{}-{}",
            std::process::id(),
            rand_suffix()
        ));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn rand_suffix() -> u64 {
        use std::time::{SystemTime, UNIX_EPOCH};
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos() as u64
    }

    #[test]
    fn caches_a_file_source_and_verifies_its_checksum() {
        let source_dir = temp_dir("source");
        let source_path = source_dir.join("kernel.bin");
        fs::write(&source_path, b"fake kernel bytes").unwrap();
        let checksum = sha256_hex(b"fake kernel bytes");

        let cache = ImageCache::new(temp_dir("cache"));
        assert!(!cache.is_cached(ImageKind::Kernel, &checksum));

        let cached_path = cache
            .ensure_cached(
                ImageKind::Kernel,
                &format!("file://{}", source_path.display()),
                &checksum,
            )
            .unwrap();

        assert!(cache.is_cached(ImageKind::Kernel, &checksum));
        assert_eq!(fs::read(&cached_path).unwrap(), b"fake kernel bytes");
    }

    #[test]
    fn cached_images_are_stored_read_only() {
        use std::os::unix::fs::PermissionsExt;
        let source_dir = temp_dir("source");
        let source_path = source_dir.join("rootfs.img");
        fs::write(&source_path, b"image bytes").unwrap();
        let checksum = sha256_hex(b"image bytes");

        let cache = ImageCache::new(temp_dir("cache"));
        let cached_path = cache
            .ensure_cached(
                ImageKind::Rootfs,
                &format!("file://{}", source_path.display()),
                &checksum,
            )
            .unwrap();

        let mode = fs::metadata(&cached_path).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o444);
    }

    #[test]
    fn an_image_cached_writable_is_made_read_only_on_its_next_use() {
        use std::os::unix::fs::PermissionsExt;
        let cache = ImageCache::new(temp_dir("cache"));
        let checksum = sha256_hex(b"older image");
        let dest = cache.path_for(ImageKind::Rootfs, &checksum);
        fs::create_dir_all(dest.parent().unwrap()).unwrap();
        fs::write(&dest, b"older image").unwrap();
        fs::set_permissions(&dest, fs::Permissions::from_mode(0o644)).unwrap();

        cache
            .ensure_cached(ImageKind::Rootfs, "file:///unused", &checksum)
            .unwrap();

        let mode = fs::metadata(&dest).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o444);
    }

    #[test]
    fn a_second_call_does_not_refetch() {
        let source_dir = temp_dir("source");
        let source_path = source_dir.join("rootfs.img");
        fs::write(&source_path, b"fake rootfs bytes").unwrap();
        let checksum = sha256_hex(b"fake rootfs bytes");

        let cache = ImageCache::new(temp_dir("cache"));
        let source_url = format!("file://{}", source_path.display());

        cache
            .ensure_cached(ImageKind::Rootfs, &source_url, &checksum)
            .unwrap();

        // Remove the source - if this call tried to refetch, it would
        // now fail. It shouldn't try: the cache already has a
        // verified copy.
        fs::remove_file(&source_path).unwrap();
        let result = cache.ensure_cached(ImageKind::Rootfs, &source_url, &checksum);
        assert!(result.is_ok());
    }

    #[test]
    fn a_corrupted_download_is_rejected_not_cached() {
        let source_dir = temp_dir("source");
        let source_path = source_dir.join("kernel.bin");
        fs::write(&source_path, b"actual bytes").unwrap();

        let cache = ImageCache::new(temp_dir("cache"));
        let wrong_checksum = sha256_hex(b"different bytes entirely");

        let result = cache.ensure_cached(
            ImageKind::Kernel,
            &format!("file://{}", source_path.display()),
            &wrong_checksum,
        );

        assert!(matches!(result, Err(CacheError::ChecksumMismatch { .. })));
        assert!(!cache.is_cached(ImageKind::Kernel, &wrong_checksum));
    }

    #[test]
    fn an_unsupported_source_scheme_is_a_typed_error() {
        let cache = ImageCache::new(temp_dir("cache"));
        let result = cache.ensure_cached(ImageKind::Kernel, "s3://bucket/key", "deadbeef");
        assert!(matches!(result, Err(CacheError::UnsupportedSource(_))));
    }

    #[test]
    fn fetches_and_verifies_over_plain_http() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let body = b"image bytes served over http".to_vec();
        let body_for_server = body.clone();

        let handle = thread::spawn(move || {
            let (mut conn, _) = listener.accept().unwrap();
            let _request = http::read_request(&mut conn).unwrap();
            http::write_response(&mut conn, 200, &body_for_server).unwrap();
            conn.flush().unwrap();
        });

        let checksum = sha256_hex(&body);
        let cache = ImageCache::new(temp_dir("cache"));
        let url = format!("http://{addr}/images/kernel");

        let cached_path = cache
            .ensure_cached(ImageKind::Kernel, &url, &checksum)
            .unwrap();
        handle.join().unwrap();

        assert_eq!(fs::read(&cached_path).unwrap(), body);
    }
}
