# image-pipeline

Builds the minimal Linux kernel + rootfs image pair that node-agent boots
every Firecracker microVM from: just enough Linux to run an
`erlang-shipment` release, nothing else. See
[`docs/design.md`](docs/design.md) for the interface contract with
node-agent (confirmed against its actual merged code, not guessed), what
each design decision trades off, and what could/couldn't be verified
without Docker or `/dev/kvm` in this development environment.

## Layout

- `init/` — PID 1 for the guest (Rust, static musl binary): mounts
  `/proc`/`/sys`/`/dev`, attaches the console, execs the release's own
  `entrypoint.sh`, reaps it, powers the VM off when it exits.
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
- `rootfs/` — stages init + busybox + the erlang runtime + an
  `erlang-shipment` directory and formats the result as an ext4 image
  (`mkfs.ext4 -d`, no loopback mount or root privileges needed).
- `verify/` — `check-image-size.sh` (always runs, asserts <50MB) and
  `boot-time-test.sh` (needs `/dev/kvm`, asserts <300ms median boot).

## Building

Needs Docker (for the pinned `init`/`kernel`/`busybox`/`erlang` builds)
and, on Linux, `e2fsprogs` for the rootfs assembly step.

```sh
cd image-pipeline
make init kernel busybox erlang

# RELEASE_DIR is any `gleam export erlang-shipment` output directory
# (or the erlang.mk/rebar3/mix release equivalent) — a plain directory
# with entrypoint.sh at its root, not something this pipeline builds
# itself. For example, against this repo's own control-plane:
#   (cd ../control-plane && gleam export erlang-shipment)
RELEASE_DIR=../control-plane/build/erlang-shipment make rootfs

make verify-size    # always runs
make verify-boot    # needs /dev/kvm — skips cleanly if unavailable
```

`make rootfs-debug` builds a second image with the full BusyBox applet
set installed, for troubleshooting via `init=/bin/sh` — not shipped to
production, see `docs/design.md` §2b.

Output artifacts land in `out/`: `vmlinux`, `busybox`, `init`, `erlang/`
(the runtime tree) plus `erlang-libs/` (its vendored shared-library
closure), `rootfs.ext4` (and `rootfs-debug.ext4`), each top-level file
with a `.sha256` next to it — the same checksums node-agent's
`image_cache` expects when fetching them
(`kernel_sha256`/`rootfs_sha256` in its `VmConfig`, see
`node-agent/src/image_cache.rs`).

## CI

[`.github/workflows/image-pipeline.yml`](../.github/workflows/image-pipeline.yml)
builds the whole pipeline (including a real `erlang-shipment` export
from `control-plane/`, using the same pinned OTP/gleam versions
`control-plane.yml` uses) and runs both verification checks on every
push — the size check unconditionally, the boot-time check wherever the
runner has `/dev/kvm`.
