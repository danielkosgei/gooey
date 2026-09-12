# Reproducible build of the init binary: pinned Debian base (by digest),
# pinned Rust toolchain (via rustup, pinned version), static musl target
# so the rootfs never needs a libc.so.
FROM debian:bookworm-slim@sha256:88200866dfff7ea7f5cbcb6ec7c8a701889efe6fe859fe64d6990e4b07ea4171

# libc6-dev is needed even though the final binary is a static musl
# build: build scripts/proc-macros (the `libc` crate's own build.rs
# among them) compile and link for the *host* target during the build,
# and `gcc` alone (with --no-install-recommends dropping its Recommends,
# where libc6-dev normally rides along) isn't enough for that host link
# to succeed - found via a real CI failure (missing crti.o/Scrt1.o/-lc),
# not guessed up front.
RUN apt-get update && apt-get install -y --no-install-recommends \
    curl ca-certificates gcc libc6-dev musl-tools \
    && rm -rf /var/lib/apt/lists/*

ARG RUST_VERSION=1.98.1
ENV RUSTUP_HOME=/opt/rustup CARGO_HOME=/opt/cargo PATH=/opt/cargo/bin:$PATH

RUN curl -fsSL https://sh.rustup.rs | sh -s -- -y \
      --default-toolchain "${RUST_VERSION}" \
      --target x86_64-unknown-linux-musl \
      --profile minimal

WORKDIR /src
COPY Cargo.toml Cargo.lock* ./
COPY src ./src

# musl-gcc as the linker: gives a genuinely static binary (no libc.so
# dependency at all), unlike glibc's static linking which still pulls in
# NSS shared objects for some functionality this binary doesn't need
# anyway (name resolution, etc).
ENV CARGO_TARGET_X86_64_UNKNOWN_LINUX_MUSL_LINKER=musl-gcc
RUN cargo build --release --target x86_64-unknown-linux-musl

RUN mkdir -p /out && cp target/x86_64-unknown-linux-musl/release/init /out/init
