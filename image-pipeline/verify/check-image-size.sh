#!/usr/bin/env bash
# Fails the build if an image exceeds its own size target. Deliberately
# the easy, always-runnable check (just a file size) - unlike
# boot-time-test.sh, this needs no /dev/kvm and always runs in CI, so a
# size regression is caught immediately rather than only when someone
# happens to run the boot-time test on real KVM hardware.
#
# Two images, two budgets, not one shared number - see
# ../docs/design.md §2e for why they were split apart in the first
# place: rootfs.ext4 (busybox + init + one deployment's own release) is
# now back near this pipeline's original per-deployment target, while
# erts-drive.ext4 (the shared Erlang/OTP runtime - the same bytes for
# every deployed app, see rootfs/build-erts-drive.sh) carries the bulk
# of what used to inflate every single rootfs.ext4 before the split.
set -euo pipefail

IMAGE="${1:-$(dirname "$0")/../out/rootfs.ext4}"
[ -f "$IMAGE" ] || { echo "no such image: $IMAGE" >&2; exit 1; }

default_limit_mib() {
  case "$(basename "$1")" in
    rootfs.ext4|rootfs-debug.ext4)
      # Back near this pipeline's original <50MB per-deployment target -
      # realistic again now that the ~40MB Erlang/OTP runtime lives in
      # its own shared erts-drive.ext4 instead of being duplicated into
      # every single deployment's own image (see ../docs/design.md §2e).
      # A real build against control-plane's own erlang-shipment release
      # (13MB) measured well under this - real headroom for a bigger
      # customer release, not a number picked to just barely pass.
      echo 50
      ;;
    erts-drive.ext4)
      # Measured ~61MB (42MB runtime+libs content + ext4 metadata
      # overhead - see erlang/build.sh's own output and
      # ../docs/design.md §4/§2e). This image is fetched/cached once per
      # node (node-agent's image cache is already sha256-content-
      # addressed - see node-agent/src/image_cache.rs), not once per
      # deployment, so its own budget is intentionally separate from -
      # and can be more generous than - rootfs.ext4's.
      echo 80
      ;;
    *)
      echo "no default size limit known for $(basename "$1") - pass one explicitly as \$2" >&2
      exit 1
      ;;
  esac
}

LIMIT_MIB="${2:-$(default_limit_mib "$IMAGE")}"

size_bytes="$(stat -c%s "$IMAGE" 2>/dev/null || stat -f%z "$IMAGE")"
size_mib=$(( size_bytes / 1024 / 1024 ))

echo "$IMAGE: ${size_mib} MiB (limit ${LIMIT_MIB} MiB)"

if [ "$size_mib" -ge "$LIMIT_MIB" ]; then
  echo "FAIL: $(basename "$IMAGE") is ${size_mib} MiB, over the ${LIMIT_MIB} MiB target" >&2
  exit 1
fi

echo "OK"
