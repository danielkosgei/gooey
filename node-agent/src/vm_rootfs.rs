//! Per-VM writable root filesystems.
//!
//! The rootfs a VM boots from is attached read-write (the guest's own
//! filesystem, e.g. the hot-upgrade guest agent's `/release/releases`),
//! so it can't be `ImageCache`'s content-addressed file itself: guest
//! writes would change the cached bytes out from under the sha256 they
//! are cached under, and two VMs started from the same image would mount
//! one ext4 file read-write at the same time. Every VM gets its own copy
//! in the runtime dir instead, created at launch and deleted in the
//! launcher's `cleanup`.
//!
//! The copy is a reflink (`FICLONE`) where the filesystem supports it
//! (btrfs, XFS with reflink): constant time, and blocks are only
//! duplicated when the guest actually writes them. Anywhere else it
//! falls back to a real in-kernel copy (`copy_file_range` via
//! `std::io::copy`). A rootfs is small - init, busybox, the glibc closure
//! and one release, 16-20 MiB for the images image-pipeline builds, with
//! the ~50 MiB Erlang runtime on the shared read-only erts drive - so a
//! full copy costs tens of milliseconds and 16-20 MiB per running VM.
//! See docs/design.md §1d for the measurements.
//!
//! A VM's root disk is therefore ephemeral: anything the guest writes to
//! it is gone once the VM stops, and a restarted VM boots the pristine
//! image again.

use std::fs::{self, File, OpenOptions};
use std::io;
use std::os::fd::AsRawFd;
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CopyMethod {
    Reflink,
    Copy,
}

/// Where VM `vm_id`'s own writable rootfs lives - next to its API socket
/// and console log (see `firecracker::default_socket_path`).
pub fn path_for(runtime_dir: &Path, vm_id: &str) -> PathBuf {
    runtime_dir.join(format!("{vm_id}.rootfs.ext4"))
}

/// Creates `dest` as a private, writable copy of `cached`, replacing any
/// stale copy a previous run of the same VM id left behind.
pub fn prepare(cached: &Path, dest: &Path) -> io::Result<CopyMethod> {
    remove(dest)?;
    let mut source = File::open(cached)?;
    // 0644 regardless of the source's mode: the cached image is read-only
    // (see `ImageCache::ensure_cached`), the copy must not be.
    let mut target = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o644)
        .open(dest)?;

    let result = if reflink(&source, &target) {
        Ok(CopyMethod::Reflink)
    } else {
        io::copy(&mut source, &mut target).map(|_| CopyMethod::Copy)
    };
    if result.is_err() {
        drop(target);
        let _ = fs::remove_file(dest);
    }
    result
}

/// Idempotent: a copy that's already gone is not an error.
pub fn remove(path: &Path) -> io::Result<()> {
    match fs::remove_file(path) {
        Err(e) if e.kind() != io::ErrorKind::NotFound => Err(e),
        _ => Ok(()),
    }
}

/// `false` whenever the filesystem can't share extents between the two
/// files (ext4, tmpfs, different filesystems) - the caller then copies.
fn reflink(source: &File, target: &File) -> bool {
    // SAFETY: both descriptors are open for the duration of the call, and
    // FICLONE takes the source descriptor as its plain integer argument.
    unsafe { libc::ioctl(target.as_raw_fd(), libc::FICLONE, source.as_raw_fd()) == 0 }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    fn temp_dir(label: &str) -> PathBuf {
        use std::time::{SystemTime, UNIX_EPOCH};
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!(
            "vm-rootfs-test-{label}-{}-{nanos}",
            std::process::id()
        ));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn read_only_image(dir: &Path, bytes: &[u8]) -> PathBuf {
        let path = dir.join("cached.ext4");
        fs::write(&path, bytes).unwrap();
        fs::set_permissions(&path, fs::Permissions::from_mode(0o444)).unwrap();
        path
    }

    #[test]
    fn each_vm_gets_its_own_rootfs_path_in_the_runtime_dir() {
        let runtime = Path::new("/run/gooey");
        assert_eq!(
            path_for(runtime, "vm-1"),
            PathBuf::from("/run/gooey/vm-1.rootfs.ext4")
        );
        assert_ne!(path_for(runtime, "vm-1"), path_for(runtime, "vm-2"));
    }

    #[test]
    fn the_copy_is_writable_and_writes_never_reach_the_cached_image() {
        let dir = temp_dir("isolation");
        let cached = read_only_image(&dir, b"pristine image bytes");
        let copy = path_for(&dir, "vm-1");

        prepare(&cached, &copy).unwrap();
        assert_eq!(fs::read(&copy).unwrap(), b"pristine image bytes");

        // What a guest does to its root disk.
        fs::write(&copy, b"guest wrote here").unwrap();

        assert_eq!(fs::read(&cached).unwrap(), b"pristine image bytes");
        let mode = fs::metadata(&copy).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o644);
    }

    #[test]
    fn two_vms_from_one_image_get_independent_copies() {
        let dir = temp_dir("independent");
        let cached = read_only_image(&dir, b"shared image");
        let a = path_for(&dir, "vm-a");
        let b = path_for(&dir, "vm-b");

        prepare(&cached, &a).unwrap();
        prepare(&cached, &b).unwrap();
        fs::write(&a, b"vm-a state").unwrap();

        assert_eq!(fs::read(&b).unwrap(), b"shared image");
        assert_eq!(fs::read(&cached).unwrap(), b"shared image");
    }

    #[test]
    fn a_stale_copy_from_a_previous_run_is_replaced() {
        let dir = temp_dir("stale");
        let cached = read_only_image(&dir, b"fresh image");
        let copy = path_for(&dir, "vm-1");
        fs::write(&copy, b"left over from a crashed run").unwrap();

        prepare(&cached, &copy).unwrap();

        assert_eq!(fs::read(&copy).unwrap(), b"fresh image");
    }

    #[test]
    fn a_missing_cached_image_fails_without_leaving_a_copy_behind() {
        let dir = temp_dir("missing");
        let copy = path_for(&dir, "vm-1");

        assert!(prepare(&dir.join("not-there.ext4"), &copy).is_err());
        assert!(!copy.exists());
    }

    #[test]
    fn remove_is_idempotent() {
        let dir = temp_dir("remove");
        let cached = read_only_image(&dir, b"image");
        let copy = path_for(&dir, "vm-1");
        prepare(&cached, &copy).unwrap();

        remove(&copy).unwrap();
        assert!(!copy.exists());
        remove(&copy).unwrap();
    }
}
