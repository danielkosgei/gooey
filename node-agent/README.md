# node-agent

Per-host agent for launching, stopping, and monitoring Firecracker
microVMs. See [`docs/design.md`](docs/design.md) for the architecture,
the decisions this task made explicitly (language, no Jailer, addressing
scheme), and the real verification that was run against a stand-in for
`firecracker` (this environment has no `/dev/kvm`).

## Layout

- `src/http.rs` — minimal HTTP/1.1 read/write, shared by the Firecracker
  client and this agent's own server.
- `src/firecracker.rs` — a thin client for Firecracker's API over its
  Unix-socket control interface.
- `src/process.rs` — spawns and monitors a VM's OS process for exit.
- `src/image_cache.rs` — content-addressed (sha256) kernel/rootfs/erts
  cache. The erts image (the shared Erlang/OTP runtime every VM on a
  node attaches identically - see
  `image-pipeline/rootfs/build-erts-drive.sh`) is fetched and cached
  exactly once per node this way, no matter how many different apps
  end up deployed to it.
- `src/network.rs` — per-VM tap device create/delete and addressing.
- `src/vm_manager.rs` — the registry: start/stop/status, exit-event
  bookkeeping. Production VM launching is real (`FirecrackerLauncher`);
  tests inject a fake in its place (see `docs/design.md` for why).
- `src/observe.rs` — relays runtime-health snapshots from a VM's own
  observe agent (the BEAM's processes, memory, mailboxes, supervision tree;
  sampled inside the guest, see
  [`control-plane/docs/node-observability.md`](../control-plane/docs/node-observability.md))
  for `GET /vms/:id/observe`.
- `src/api.rs` — this agent's own local HTTP API: the interface a future
  scheduler (or a human, during development) drives it through.
- `src/config.rs` — environment-variable configuration.
- `test-harness/` — builds and runs this agent's real binary against a
  stand-in for Firecracker's own API (no `/dev/kvm` needed) - what
  `control-plane`'s own cold-deploy-flow tests provision against; see
  `../control-plane/docs/cold-deploy.md`.

## Running it

Needs `firecracker` on `PATH` (or `NODE_AGENT_FIRECRACKER_BINARY`
pointed at it), `ip` (`iproute2`), and `CAP_NET_ADMIN` + `/dev/net/tun`
access to manage tap devices.

```sh
cargo build
cargo test              # 40 tests, no special privileges/hardware needed
cargo fmt -- --check
cargo clippy --all-targets -- -D warnings
```

```sh
export NODE_AGENT_NODE_ID=<this-node-id-in-the-registry>
export NODE_AGENT_LISTEN_ADDR=0.0.0.0:7777    # default
export NODE_AGENT_RUNTIME_DIR=/var/lib/gooey/run       # default
export NODE_AGENT_IMAGE_CACHE_DIR=/var/lib/gooey/images # default
cargo run
```

```sh
# Start a VM
curl -X POST http://localhost:7777/vms -d '{
  "vm_id": "app-1",
  "kernel_source": "file:///path/to/vmlinux",
  "kernel_sha256": "...",
  "rootfs_source": "file:///path/to/rootfs.ext4",
  "rootfs_sha256": "...",
  "erts_source": "file:///path/to/erts-drive.ext4",
  "erts_sha256": "...",
  "vcpu_count": 1,
  "mem_size_mib": 128
}'

curl http://localhost:7777/vms              # list
curl http://localhost:7777/vms/app-1        # status
curl -X DELETE http://localhost:7777/vms/app-1          # graceful stop
curl -X DELETE 'http://localhost:7777/vms/app-1?force=true'  # SIGKILL
```
