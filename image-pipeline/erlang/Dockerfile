# Reproducible build of a minimal Erlang/OTP runtime (ERTS + the small
# set of OTP applications a compiled `gleam export erlang-shipment`
# release actually needs) - see ../docs/design.md's ERTS-bundling
# section for why this exists at all: that export ships only compiled
# `.beam` files, not a runtime, and its own generated `entrypoint.sh`
# does a bare `exec erl`, relying on the target already having Erlang
# installed. This component is what makes that true inside the guest.
#
# Same pinned-Debian-base-by-digest convention as kernel/busybox/init,
# but *not* statically linked like them: OTP's `crypto` application is
# a NIF that dlopen()s at runtime, and OTP's own build system has no
# real support for producing it (or the rest of ERTS) as a musl static
# binary - building OTP from source against musl is a materially
# bigger, riskier undertaking than the alternative taken here, which is
# to keep the normal glibc-dynamic build OTP's own build system is
# actually built and tested against, and vendor its small runtime
# shared-library closure into the rootfs instead (see
# ../rootfs/build-rootfs.sh's own comment on this - `erlang/build.sh`
# computes that closure with `ldd` right after this image produces the
# install tree). `--disable-dynamic-ssl-lib` below at least keeps that
# closure from also needing libssl/libcrypto - OpenSSL is linked
# statically into the crypto NIF instead, so only glibc itself needs
# vendoring, not OpenSSL too.
FROM debian:bookworm-slim@sha256:88200866dfff7ea7f5cbcb6ec7c8a701889efe6fe859fe64d6990e4b07ea4171

RUN apt-get update && apt-get install -y --no-install-recommends \
    build-essential autoconf m4 libssl-dev zlib1g-dev \
    curl ca-certificates file \
    && rm -rf /var/lib/apt/lists/*

# Pinned per erlang/build.sh's own OTP_VERSION/OTP_SHA256 - passed as
# build args so bumping the pinned version is a one-line change there,
# not a Dockerfile edit (same convention as kernel/build.sh).
ARG OTP_VERSION
ARG OTP_SHA256

WORKDIR /build
RUN curl -fsSL -o otp_src.tar.gz \
      "https://github.com/erlang/otp/releases/download/OTP-${OTP_VERSION}/otp_src_${OTP_VERSION}.tar.gz" \
    && echo "${OTP_SHA256}  otp_src.tar.gz" | sha256sum -c - \
    && tar xzf otp_src.tar.gz \
    && mv "otp_src_${OTP_VERSION}" src \
    && rm otp_src.tar.gz

WORKDIR /build/src

# --without-termcap: no interactive shell runs in this guest (entrypoint.sh
# always passes -noshell - see init/src/main.rs), so there's nothing for
# a line-editing terminal library to do.
# --without-javac: jinterface (Java<->Erlang C-node bridge) needs a JDK
# we deliberately don't install - not relevant to running a compiled
# BEAM release. wx/odbc auto-skip the same way, for the same reason
# (no wxWidgets/unixODBC dev headers installed either) - see this
# component's own configure output for confirmation, not a guess.
# --disable-dynamic-ssl-lib: statically links OpenSSL into the crypto
# NIF instead of dlopen()-ing a separate libssl.so/libcrypto.so at
# runtime - see the module comment above for why this matters for what
# has to be vendored into the rootfs.
RUN ./configure --prefix=/erlang \
      --without-termcap \
      --without-javac \
      --disable-dynamic-ssl-lib

RUN make -j"$(nproc)"
RUN make install

# Applications kept: kernel/stdlib (required), sasl (release/logging
# support real deployments expect), crypto/asn1/public_key/ssl (a
# customer Gleam app reaching for TLS - e.g. a Postgres connection, as
# control-plane's own `pog` dependency can - needs the full chain, not
# just crypto alone).
#
# Applications removed post-install (built successfully - nothing here
# was auto-skipped - but deliberately not shipped): GUI/observability
# tooling with no place in a headless single-release guest (wx,
# debugger, observer, et), enterprise protocol stacks no Gleam app in
# this system uses (megaco, snmp, diameter, ic, jinterface, erl_interface,
# odbc, eldap, ftp, tftp, ssh - no Gleam app here runs an SSH server or
# needs one to deploy), dev/build-time-only tooling with nothing to do
# at runtime (common_test, eunit, dialyzer, edoc, reltool, tools,
# parsetools, syntax_tools, xmerl, os_mon, inets, mnesia), and
# `compiler`/`runtime_tools` - genuinely useful in general, but nothing
# a compiled release actually calls at runtime (compiled `.beam` files
# don't need `compiler` present to *run*, only to be produced in the
# first place - that already happened before `gleam export
# erlang-shipment`), cut once real measurement (see
# ../docs/design.md §2d/§4) showed a real ERTS is a much bigger size
# cost than this rootfs's <50MB target was set expecting. Trimming
# these is a size/functionality trade-off, not a correctness
# requirement - see ../docs/design.md for the measured impact and how
# to add one back if a future customer app genuinely needs it
# (inets/mnesia are the most likely candidates).
RUN cd /erlang/lib/erlang/lib && rm -rf \
      wx-* debugger-* observer-* et-* \
      megaco-* snmp-* diameter-* ic-* jinterface-* erl_interface-* \
      odbc-* eldap-* ftp-* tftp-* ssh-* \
      common_test-* eunit-* dialyzer-* edoc-* reltool-* tools-* \
      parsetools-* syntax_tools-* xmerl-* os_mon-* inets-* mnesia-* \
      compiler-* runtime_tools-*

# Docs/man/src/examples/include cost real space and are never read at
# runtime by a compiled release (only each app's own ebin/*.beam is) -
# same "ship what actually runs, not what a developer's workstation
# wants" principle as busybox's applet trimming in rootfs/build-rootfs.sh.
# `lib/erlang/usr` (headers + `libei.a`/`libei_st.a`) is the C-node/NIF
# *development* kit - needed to compile a NIF or C-node against this
# install, never touched by running one that's already compiled.
# `crypto`'s own `otp_test_engine.so` (4.1MB by itself - nearly as
# large as the real `crypto.so` NIF) is a fake OpenSSL engine that only
# exists for `crypto`'s own test suite (removed above, `common_test`/
# `eunit`) to load; no application code ever dlopen()s it.
RUN find /erlang/lib/erlang/lib -maxdepth 2 -type d \
      \( -name doc -o -name src -o -name examples -o -name c_src -o -name java_src \) \
      -exec rm -rf {} + \
    && rm -rf /erlang/lib/erlang/erts-*/doc /erlang/lib/erlang/man \
              /erlang/lib/erlang/misc /erlang/lib/erlang/erts-*/src \
              /erlang/lib/erlang/usr \
              /erlang/lib/erlang/lib/crypto-*/priv/lib/otp_test_engine.so

# Strips debug symbols from every ELF this build produced - `file` (not
# just extension matching) so it only ever touches real ELF binaries/
# shared objects, never a .beam file or a shell script that happens to
# be executable.
RUN find /erlang -type f -perm -u+x -exec sh -c \
      'file "$1" | grep -q ELF && strip --strip-unneeded "$1" || true' _ {} \;

# The runtime shared-library closure this build actually needs: every
# unique .so `ldd` reports for every ELF binary/NIF .so in the installed
# tree, found by asking the dynamic linker what each one needs rather
# than guessing a fixed list (a different OTP/OpenSSL/Debian combination
# could need a different set) - plus the dynamic linker/interpreter
# itself, found via each executable's own PT_INTERP header (`readelf
# -p .interp`) since that's not something `ldd` lists alongside a
# binary's DT_NEEDED entries. Deliberately done here, inside the same
# Debian bookworm build environment the binaries were actually linked
# in, rather than in erlang/build.sh on whatever host runs it - `ldd`/
# `readelf` only give correct answers about a Linux ELF tree when run
# somewhere that can actually load/interpret one (a real problem hit
# while building this: running them against this tree from a non-Linux
# host silently produced nothing, not an error).
#
# Each collected path is reproduced as a *chain*, not collapsed
# straight to its final real file: `/lib -> usr/lib` and
# `/lib64 -> usr/lib64` (Debian bookworm's merged-`/usr` layout, as
# *directory* symlinks) cover most of this closure's files, whose only
# difference between the referenced path and the real one is that
# directory-level merge. But the dynamic linker itself is a real
# counter-example, found by actually testing the vendored closure
# against a real ELF load rather than trusting the theory: `readelf`'s
# reported interpreter path, `/lib64/ld-linux-x86-64.so.2`, is itself a
# *file*-level symlink sideways into `/lib/x86_64-linux-gnu/...` (a
# different directory the top-level merge alone doesn't reach), which
# is in turn reached under `/usr/lib/...` only via the `/lib` merge - a
# real two-hop chain. Collapsing straight to the final real path
# (`readlink -f`, tried first) silently produced a rootfs where the
# kernel's ELF loader could not find the interpreter it was told to use
# - `erlexec` failed with a plain, uninformative "not found" (the
# same misleading message a *missing* interpreter and a *missing
# target binary* both produce - found by actually chrooting into a
# built rootfs and running the real entrypoint.sh, not guessed).
# Walking and replicating every symlink hop exactly (`ln -sfn`,
# preserving each hop's own literal target string) is what actually
# reproduces what the source system has, regardless of how many hops
# a given library needs - correct by construction rather than by
# guessing which libraries are "simple" enough for the two-symlink
# shortcut above to cover alone.
#
# Deliberately excludes anything that resolves under `/erlang` itself:
# running `ldd` *on* a shared object (as opposed to on a binary that
# merely depends on one) is exactly what every NIF `.so` in this tree
# looks like to the `find | xargs ldd` pass below, and glibc's `ldd`
# resolves a shared object argument's own SONAME back to its own real
# path as if it were a dependency - a real, surprising result hit while
# building this (`crypto.so` and friends were "vendoring" copies of
# themselves). Nothing under `/erlang` is ever a genuine external
# runtime dependency regardless - it's already shipped by this same
# build - so this filter is correct, not just a workaround.
RUN mkdir -p /out/erlang-libs/usr/lib /out/erlang-libs/usr/lib64 && \
    ln -s usr/lib /out/erlang-libs/lib && \
    ln -s usr/lib64 /out/erlang-libs/lib64 && \
    { \
      find /erlang -type f -perm -u+x -exec sh -c \
        'file "$1" | grep -q ELF && echo "$1"' _ {} \; \
      | xargs -r ldd 2>/dev/null \
      | grep -oE '/[^ ]+\.so[0-9.]*' ; \
      find /erlang -type f -perm -u+x -exec sh -c \
        'file "$1" | grep -q "ELF.*executable" && readelf -p .interp "$1" 2>/dev/null' \; \
      | grep -oE '/[^]]+\.so[0-9.]*' ; \
    } | sort -u | while IFS= read -r so; do \
      [ -n "$so" ] || continue; \
      case "$(readlink -f "$so")" in /erlang/*) continue ;; esac; \
      cur="$so"; \
      while [ -L "$cur" ]; do \
        target="$(readlink "$cur")"; \
        mkdir -p "/out/erlang-libs$(dirname "$cur")"; \
        ln -sfn "$target" "/out/erlang-libs$cur"; \
        case "$target" in \
          /*) cur="$target" ;; \
          *) cur="$(dirname "$cur")/$target" ;; \
        esac; \
      done; \
      mkdir -p "/out/erlang-libs$(dirname "$cur")"; \
      cp -a "$cur" "/out/erlang-libs$cur"; \
    done

RUN mkdir -p /out && cp -a /erlang /out/erlang
