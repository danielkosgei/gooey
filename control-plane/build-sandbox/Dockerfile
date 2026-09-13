# Isolated environment for running `gleam deps download` and `gleam
# export erlang-shipment` against arbitrary, untrusted user Gleam
# projects (see build/sandbox.gleam, which runs this image) - never on
# the control-plane host.
#
# Pinned to gleam-lang's own published image (by digest, not just tag,
# matching this repo's convention - see image-pipeline's Dockerfiles),
# specifically because it already bundles gleam 1.18.1 on Erlang/OTP 29
# - the exact versions `.github/workflows/control-plane.yml` and
# `image-pipeline.yml` already pin via `erlef/setup-beam`, verified
# directly (`gleam --version`, `erl -version`, `rebar3 --version`
# inside this exact image) rather than assumed. Hand-installing OTP
# from Debian's own packages instead was considered and rejected: it
# risks landing on a *different* OTP point release than what's pinned
# everywhere else in this repo, which is exactly the version-skew
# failure mode this component's own task brief calls out as a real
# risk ("build-environment Erlang/OTP must match the deploy rootfs
# image version, or shipments fail to boot").
FROM ghcr.io/gleam-lang/gleam:v1.18.1-erlang@sha256:b40ac48b22a74e7b7674a9221256df9d96fd2ff15aac3cf85c18d538c25690be

# build/sandbox.gleam bind-mounts the project being built here.
WORKDIR /workspace
