# Reproducible build of the microVM kernel: pinned Debian base (by digest,
# not tag), pinned Linux source (by version + published sha256), pinned
# config (Firecracker's own reference CI config for this exact kernel
# line - see reference-configs/README.md). Two people (or CI, twice) run
# this and get a functionally identical vmlinux.
FROM debian:bookworm-slim@sha256:88200866dfff7ea7f5cbcb6ec7c8a701889efe6fe859fe64d6990e4b07ea4171

RUN apt-get update && apt-get install -y --no-install-recommends \
    build-essential bc bison flex libssl-dev libelf-dev \
    xz-utils ca-certificates curl perl rsync \
    && rm -rf /var/lib/apt/lists/*

# Pinned per image-pipeline/kernel/build.sh's own KERNEL_VERSION/
# KERNEL_SHA256 - passed as build args so bumping the pinned version is a
# one-line change in build.sh, not a Dockerfile edit.
ARG KERNEL_VERSION
ARG KERNEL_SHA256

WORKDIR /build

RUN curl -fsSL -o linux.tar.xz \
      "https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-${KERNEL_VERSION}.tar.xz" \
    && echo "${KERNEL_SHA256}  linux.tar.xz" | sha256sum -c - \
    && tar xf linux.tar.xz \
    && mv "linux-${KERNEL_VERSION}" linux-src \
    && rm linux.tar.xz

COPY reference-configs/microvm-kernel-ci-x86_64-6.1.config /build/linux-src/.config

# One deliberate change on top of Firecracker's own reference config,
# applied via scripts/config rather than hand-editing the checked-in
# file (see reference-configs/README.md - keeps the diff against their
# upstream config visible instead of silent): disable crypto algorithm
# self-tests. Found via real boot-time profiling
# (image-pipeline/verify/profile-initcalls.sh against a bare-metal KVM
# boot - see docs/design.md #4), not guessed - crypto_algapi_init alone
# was 87ms of a 311ms total boot (53% of all initcall time combined),
# and CONFIG_CRYPTO_MANAGER_DISABLE_TESTS was unset, i.e. every
# registered algorithm self-tests synchronously at boot. This is a
# fixed-purpose appliance image built from a pinned, checksummed
# source tree - there's no untrusted/swappable crypto implementation
# here for self-tests to be guarding against.
RUN cd linux-src && ./scripts/config --enable CONFIG_CRYPTO_MANAGER_DISABLE_TESTS

# olddefconfig reconciles the config above (Firecracker's reference,
# generated against whatever exact 6.1.x they last regenerated it
# from, plus this file's own override) against this pinned 6.1.187
# tree, answering any new/renamed options with their defaults rather
# than prompting - deterministic given a pinned source version, and
# the standard way to apply a foreign .config to a kernel tree. See
# reference-configs/README.md for why nothing else here further trims
# the config: it's already built for exactly this (no debug info, no
# modules, no ftrace/kgdb).
RUN cd linux-src && make olddefconfig

# vmlinux (uncompressed ELF), not bzImage: Firecracker boots it directly,
# skipping kernel self-decompression - matches node-agent's own
# `kernel_image_path` convention (see node-agent/src/firecracker.rs's
# tests, which already use "/images/vmlinux").
RUN cd linux-src && make -j"$(nproc)" vmlinux

RUN mkdir -p /out && cp linux-src/vmlinux /out/vmlinux
