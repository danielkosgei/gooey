#!/usr/bin/env bash
# Fails the build if the rootfs image exceeds this component's
# base-image size target. Deliberately the easy, always-runnable check
# (just a file size) - unlike boot-time-test.sh, this needs no /dev/kvm
# and always runs in CI, so a size regression is caught immediately
# rather than only when someone happens to run the boot-time test on
# real KVM hardware.
set -euo pipefail

IMAGE="${1:-$(dirname "$0")/../out/rootfs.ext4}"
# Raised from the original <50MB target, measured and documented, not
# guessed: that number was set before anyone knew this rootfs would
# need a real Erlang/OTP runtime bundled at all (see
# ../docs/design.md §2d for why `gleam export erlang-shipment` needs
# one - it isn't self-contained). Once that became a known hard
# requirement, 50MB stopped being reachable by any real trimming -
# `erlang/Dockerfile`'s own trims already cut the runtime down to
# kernel/stdlib/sasl/crypto/asn1/public_key/ssl (kernel+stdlib+crypto+
# erts alone, the floor for *any* release with crypto support, is
# ~28MB before even counting ssl/public_key/asn1), and the vendored
# glibc closure it needs (~5MB) can't be trimmed further without
# dropping TLS or crypto support real customer apps need. A real CI
# build against control-plane's own clean erlang-shipment release
# measured 63 MiB (44 MiB staged content + ext4 metadata overhead) -
# see ../docs/design.md §4 for the full breakdown. 100 MiB leaves real
# headroom above that for a bigger customer release than control-plane's
# own tiny one, not a number picked to just barely pass today's build.
LIMIT_MIB=100

[ -f "$IMAGE" ] || { echo "no such image: $IMAGE" >&2; exit 1; }

size_bytes="$(stat -c%s "$IMAGE" 2>/dev/null || stat -f%z "$IMAGE")"
size_mib=$(( size_bytes / 1024 / 1024 ))

echo "$IMAGE: ${size_mib} MiB (limit ${LIMIT_MIB} MiB)"

if [ "$size_mib" -ge "$LIMIT_MIB" ]; then
  echo "FAIL: rootfs image is ${size_mib} MiB, over the ${LIMIT_MIB} MiB target" >&2
  exit 1
fi

echo "OK"
