#!/usr/bin/env bash
# Fails the build if the rootfs image exceeds the spec's <50MB base-image
# target. Deliberately the easy, always-runnable check (just a file
# size) - unlike boot-time-test.sh, this needs no /dev/kvm and always
# runs in CI, so a size regression is caught immediately rather than only
# when someone happens to run the boot-time test on real KVM hardware.
set -euo pipefail

IMAGE="${1:-$(dirname "$0")/../out/rootfs.ext4}"
LIMIT_MIB=50

[ -f "$IMAGE" ] || { echo "no such image: $IMAGE" >&2; exit 1; }

size_bytes="$(stat -c%s "$IMAGE" 2>/dev/null || stat -f%z "$IMAGE")"
size_mib=$(( size_bytes / 1024 / 1024 ))

echo "$IMAGE: ${size_mib} MiB (limit ${LIMIT_MIB} MiB)"

if [ "$size_mib" -ge "$LIMIT_MIB" ]; then
  echo "FAIL: rootfs image is ${size_mib} MiB, over the ${LIMIT_MIB} MiB target" >&2
  exit 1
fi

echo "OK"
