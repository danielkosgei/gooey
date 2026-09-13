# image-pipeline

Builds the minimal Linux kernel + two ext4 images that node-agent boots
every Firecracker microVM from: just enough Linux to run an
`erlang-shipment` release, nothing else. Two images, not one — a
per-deployment `rootfs.ext4` (init + busybox + one app's release) and a
shared `erts-drive.ext4` (the Erlang/OTP runtime, the same bytes for
every deployed app — see [`docs/design.md`](docs/design.md) §2e for why
they're split apart and what it saves. See that doc generally for the
interface contract with node-agent (confirmed against its actual merged
code, not guessed), what each design decision trades off, and what
could/couldn't be verified without Docker or `/dev/kvm` in this
development environment.

## Layout

- `init/` — PID 1 for the guest (Rust, static musl binary): mounts
  `/proc`/`/sys`/`/dev`, mounts the shared erts drive at `/erlang`,
  attaches the console, execs the release's own `entrypoint.sh`, reaps
  it, powers the VM off when it exits.
- `kernel/` — reproducible `vmlinux` build: pinned kernel source,
  Firecracker's own reference guest config for it.
- `busybox/` — reproducible single static BusyBox binary (`/bin/sh` for
  running the release's `entrypoint.sh` — see `docs/design.md` §2a for
  why that's execed rather than reimplemented here).
- `erlang/` — a minimal Erlang/OTP runtime (ERTS + the small application
  set a compiled release actually needs), built from source and pinned
  the same way as `kernel`/`busybox`/`init` — see `docs/design.md` §2d
  for why this exists (`gleam export erlang-shipment` ships no runtime
  at all) and why it's dynamically linked against glibc rather than
  static like the rest of this rootfs.
- `rootfs/` — two build scripts, sharing `lib-mkfs.sh`'s ext4-assembly
  tail end (`mkfs.ext4 -d`, no loopback mount or root privileges
  needed):
  - `build-rootfs.sh` stages init + busybox + an `erlang-shipment`
    release + the erlang runtime's vendored glibc closure (see
    `docs/design.md` §2e for why that closure specifically has to stay
    here rather than move to the shared drive) into `rootfs.ext4`.
  - `build-erts-drive.sh` stages the erlang runtime tree alone into
    `erts-drive.ext4` — attached to every VM as a second, shared,
    read-only block device rather than duplicated into every
    deployment's own `rootfs.ext4`.
- `verify/` — `check-image-size.sh` (always runs, its own budget per
  image — see its own comment) and `boot-time-test.sh` (needs
  `/dev/kvm`, asserts <300ms median boot).

## Building

Needs Docker (for the pinned `init`/`kernel`/`busybox`/`erlang` builds)
and, on Linux, `e2fsprogs` for the rootfs/erts-drive assembly steps.

```sh
cd image-pipeline
make init kernel busybox erts-drive

# RELEASE_DIR is any `gleam export erlang-shipment` output directory
# (or the erlang.mk/rebar3/mix release equivalent) — a plain directory
# with entrypoint.sh at its root, not something this pipeline builds
# itself. For example, against this repo's own control-plane:
#   (cd ../control-plane && gleam export erlang-shipment)
RELEASE_DIR=../control-plane/build/erlang-shipment make rootfs

make verify-size    # always runs, checks both rootfs.ext4 and erts-drive.ext4
make verify-boot    # needs /dev/kvm — skips cleanly if unavailable
```

`make rootfs-debug` builds a second image with the full BusyBox applet
set installed, for troubleshooting via `init=/bin/sh` — not shipped to
production, see `docs/design.md` §2b.

Output artifacts land in `out/`: `vmlinux`, `busybox`, `init`, `erlang/`
(the runtime tree) plus `erlang-libs/` (its vendored shared-library
closure), `rootfs.ext4` and `erts-drive.ext4` (plus `rootfs-debug.ext4`),
each top-level file with a `.sha256` next to it — the same checksums
node-agent's `image_cache` expects when fetching them
(`kernel_sha256`/`rootfs_sha256`/`erts_sha256` in its `VmConfig`, see
`node-agent/src/image_cache.rs`).

## CI

[`.github/workflows/image-pipeline.yml`](../.github/workflows/image-pipeline.yml)
builds the whole pipeline (including a real `erlang-shipment` export
from `control-plane/`, using the same pinned OTP/gleam versions
`control-plane.yml` uses) and runs both verification checks on every
push — the size checks unconditionally, the boot-time check wherever
the runner has `/dev/kvm`.
