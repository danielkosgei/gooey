# Reproducible build of a single static BusyBox binary providing /bin/sh
# (ash) plus a small set of coreutils applets - needed to run the
# erlang-shipment's own vendor-provided entrypoint.sh (see
# init/src/main.rs's module doc comment for why init execs that instead
# of reimplementing its logic). Built with every applet BusyBox ships
# (`defconfig`) but only that audited set is symlinked into the
# production rootfs (see rootfs/build-rootfs.sh's own comment for
# exactly which applets and how they were determined) - the debug
# variant symlinks the rest via `busybox --install`. One build, two
# exposure levels, rather than maintaining two separate BusyBox configs.
FROM debian:bookworm-slim@sha256:88200866dfff7ea7f5cbcb6ec7c8a701889efe6fe859fe64d6990e4b07ea4171

RUN apt-get update && apt-get install -y --no-install-recommends \
    build-essential musl-tools curl ca-certificates \
    && rm -rf /var/lib/apt/lists/*

ARG BUSYBOX_VERSION=1.38.0
# busybox.net doesn't consistently publish a signed checksums file per
# release - this was computed directly from the fetched tarball (see
# ../docs/design.md's provenance note). Re-verify against the project's
# signed git tags if you need stronger assurance than "matches what was
# fetched when this was pinned."
ARG BUSYBOX_SHA256=34f9ea6ff8636f2c9241153b9114eefa9e65674a45318ae1ef95bb5f31c53bb2

WORKDIR /build
RUN curl -fsSL -o busybox.tar.bz2 \
      "https://busybox.net/downloads/busybox-${BUSYBOX_VERSION}.tar.bz2" \
    && echo "${BUSYBOX_SHA256}  busybox.tar.bz2" | sha256sum -c - \
    && tar xjf busybox.tar.bz2 \
    && mv "busybox-${BUSYBOX_VERSION}" src \
    && rm busybox.tar.bz2

ENV CC=musl-gcc

# defconfig (every applet) reconciled onto a fully static, stripped
# build - see the module comment above for why the *config* stays full
# and exposure is trimmed at the rootfs-staging layer instead.
RUN cd src \
    && make defconfig \
    && sed -i \
         -e 's/^# CONFIG_STATIC is not set/CONFIG_STATIC=y/' \
         -e 's/^CONFIG_TC=y/# CONFIG_TC is not set/' \
       .config \
    && make oldconfig \
    && make -j"$(nproc)" busybox \
    && strip busybox

RUN mkdir -p /out && cp src/busybox /out/busybox
