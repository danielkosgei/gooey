# Builds and runs the real node-agent binary against fake_firecracker.py
# instead of real Firecracker/KVM - see that script's own comment for why
# this is a faithful enough stand-in for control-plane's own
# deploy-flow tests (test/control_plane/deploy_test.gleam and
# test/control_plane/deploy/node_agent_client_test.gleam) to drive real
# HTTP requests against.
#
# Build and run from the repo root (this Dockerfile's own directory has
# no access to ../src otherwise):
#
#   docker build -t node-agent-test -f node-agent/test-harness/Dockerfile node-agent
#   docker run -d --name node-agent-test --cap-add=NET_ADMIN \
#     --device=/dev/net/tun -p 17777:7777 node-agent-test
#
# --cap-add=NET_ADMIN and --device=/dev/net/tun are load-bearing, not
# optional: node-agent's own network.rs creates a real tap device per VM,
# which needs both. A dummy kernel/rootfs/erts image is staged at
# /var/lib/gooey/test-images/dummy (sha256
# 3372dfafea725a50230eb45cb07f759b9826b9762040d97e11e8063a9ba4a4e2) for
# tests to point VmConfig at via a file:// source.
FROM rust:1-slim-bookworm AS build
WORKDIR /src
COPY . /src
RUN cargo build

FROM debian:bookworm-slim
RUN apt-get update && apt-get install -y --no-install-recommends iproute2 python3 && rm -rf /var/lib/apt/lists/*
COPY --from=build /src/target/debug/node-agent /usr/local/bin/node-agent
COPY test-harness/fake_firecracker.py /usr/local/bin/fake-firecracker
RUN chmod +x /usr/local/bin/fake-firecracker
RUN mkdir -p /var/lib/gooey/test-images && printf 'gooey-test-image' > /var/lib/gooey/test-images/dummy
ENV NODE_AGENT_FIRECRACKER_BINARY=/usr/local/bin/fake-firecracker
ENV NODE_AGENT_NODE_ID=test-node
ENV NODE_AGENT_LISTEN_ADDR=0.0.0.0:7777
ENV NODE_AGENT_RUNTIME_DIR=/var/lib/gooey/run
ENV NODE_AGENT_IMAGE_CACHE_DIR=/var/lib/gooey/images
EXPOSE 7777
CMD ["/usr/local/bin/node-agent"]
