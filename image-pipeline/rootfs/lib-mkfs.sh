# Shared "stage a directory, format it as ext4" tail end for
# build-rootfs.sh and build-erts-drive.sh - not meant to be run
# directly, sourced with STAGING/OUT_FILE already set by the caller.
#
# Needs a Linux host with e2fsprogs (mkfs.ext4) on PATH - GitHub
# Actions' ubuntu-latest has it preinstalled; not dockerized like
# init/busybox/kernel/erlang's builds because there's nothing to make
# reproducible here beyond "same e2fsprogs behaviour," and requiring
# Docker just to shell out to a tool already on every Linux CI box
# would be pure overhead.

# $1: floor size in MiB if staged content is smaller than that (a
# fixed ext4-metadata minimum, same rationale in both callers, but
# each has its own real floor - a near-empty erts drive doesn't need
# the same headroom a release-carrying rootfs does).
build_ext4_image() {
  local floor_mib="$1"

  command -v mkfs.ext4 >/dev/null || { echo "mkfs.ext4 not found - install e2fsprogs" >&2; exit 1; }

  local content_bytes size_mb
  content_bytes="$(du -sb "$STAGING" | cut -f1)"
  # 25% headroom over staged content for ext4 metadata (inode table,
  # block bitmaps), plus the caller's own floor so small images don't
  # produce a filesystem too small for ext4's own bookkeeping to fit in.
  size_mb=$(( (content_bytes * 5 / 4 / 1024 / 1024) + 8 ))
  # Not `[ cond ] && action`: under `set -e`, a bare `cond && action`
  # whose condition is false (the common case - real content well over
  # the floor) aborts the script right here. if/else has no such trap.
  if [ "$size_mb" -lt "$floor_mib" ]; then
    size_mb="$floor_mib"
  fi

  mkdir -p "$(dirname "$OUT_FILE")"
  rm -f "$OUT_FILE"
  # No journal (-O ^has_journal): a real boot showed "EXT4-fs (vda):
  # recovery complete" on every single boot - a journal replay running
  # even though this is a freshly built, single-boot appliance image
  # with no prior crash to recover from. Both images here are built
  # fresh every time and never need crash-consistency guarantees a
  # general-purpose disk would (see docs/design.md #4) - skipping the
  # journal removes that replay from the boot-time budget entirely, at
  # no real cost for a purpose-built image like this one.
  mkfs.ext4 -q -F -O ^has_journal -b 4096 -m 0 -L "$(basename "$OUT_FILE" .ext4)" -d "$STAGING" "$OUT_FILE" "${size_mb}M"

  local actual_bytes
  actual_bytes="$(stat -c%s "$OUT_FILE" 2>/dev/null || stat -f%z "$OUT_FILE")"
  sha256sum "$OUT_FILE" | tee "$OUT_FILE.sha256"
  echo "$(basename "$OUT_FILE") built: $OUT_FILE ($(( actual_bytes / 1024 / 1024 )) MiB, staged content $(( content_bytes / 1024 / 1024 )) MiB)"
}
