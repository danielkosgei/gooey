# Rootfs/kernel image pipeline for BEAM releases

Status: **pipeline built and internally consistent; boot-time and
end-to-end boot behavior not verified in this development environment**
- no Docker daemon and no `/dev/kvm` here (Windows, no WSL distro with a
container/KVM setup already provisioned - see §5). Every artifact this
pipeline produces is real, pinned, and checksummed; what couldn't be
proven here is that they actually boot a release in under 300ms, which
needs real Linux + KVM. `.github/workflows/image-pipeline.yml` builds and
verifies the whole thing on every push, including the boot-time
assertion where the runner has `/dev/kvm` - see that workflow's run
history for the actual numbers this doc couldn't produce directly.

## 1. Interface contract with node-agent (confirmed, not guessed)

Per the task brief's own caution ("this is a direct interface contract
with [node-agent] - don't design this in isolation"), everything here
was read directly out of the already-merged node-agent code rather than
assumed:

- **Boot args**: `node-agent/src/vm_manager.rs`'s `configure_and_start`
  already sends `console=ttyS0 reboot=k panic=1
  ip=<guest_ip>::255.255.255.252::eth0:off`. This pipeline's kernel
  config is built to make that work as-is: `CONFIG_SERIAL_8250_CONSOLE`
  for `console=ttyS0`, `CONFIG_IP_PNP` for the static `ip=` param (so the
  guest needs no DHCP client or other userspace network setup - see
  kernel/reference-configs/README.md). No changes to node-agent's
  boot_args were needed or made.
- **Drive**: a single ext4 drive, `is_root_device: true` - matches
  `rootfs/build-rootfs.sh`'s output exactly.
- **Kernel path convention**: node-agent's own firecracker.rs tests
  already use `/images/vmlinux` as the example `kernel_image_path` -
  confirms an uncompressed ELF `vmlinux` (not `bzImage`), which is also
  the faster-booting choice (skips the kernel's own self-decompression
  step). `kernel/build.sh` builds exactly that.

### 1a. The stdout/stderr capture gap - flagged, not silently worked around

The task brief asks this component to "wire the release's stdout/stderr
somewhere the node agent can consume, since Firecracker VMs don't have a
normal console/tty setup by default." `init/src/main.rs` does its half of
this correctly: it attaches fd 0/1/2 to `/dev/ttyS0` before execing the
release, so the release's output reaches the serial console exactly like
`console=ttyS0` implies.

**But** `node-agent/src/process.rs`'s `spawn_and_monitor` currently
spawns firecracker with `.stdout(Stdio::null()).stderr(Stdio::null())` -
Firecracker's own process stdout (which is where a `console=ttyS0`
guest's serial output actually lands, on the host side, with no other
device configured) is discarded today. So right now, end to end, the
release's console output reaches `/dev/ttyS0` in the guest and then goes
nowhere on the host.

This is exactly the kind of "confirm the actual interface, don't guess"
situation the task brief warns about - and having confirmed it, the
honest thing is to say so rather than silently build against an
assumption. **Not fixed in this change**: modifying already-merged,
separate-PR node-agent code is a bigger blast radius than this task's
own scope, and the fix is small and well-defined enough to be its own
follow-up rather than smuggled into this one. Concrete, not vague: the
fix is changing those two `Stdio::null()` calls in
`node-agent/src/process.rs` to `Stdio::piped()` (or a per-VM log file
opened by `FirecrackerLauncher::launch` before spawning) and having
something read/forward that stream - a few lines, not a redesign.

`init/src/main.rs` also emits one clearly greppable line right before
powering off - `init: release exited status=exit code=<n>` or
`status=signal signal=<n>` - specifically so that whatever eventually
consumes the console stream has the release's actual exit status
available, not just raw BEAM output. See §1b for why this line matters
more than it might look like it should.

### 1b. A related ambiguity worth knowing about before relying on this

Firecracker's own host-side process exit code reflects *Firecracker's*
clean shutdown (guest called `reboot(RB_POWER_OFF)`, ACPI S5, Firecracker
exits 0), not the release's exit code - `node_manager.rs`'s
`VmStatus::Stopped` vs `Crashed` distinction currently keys off whether
*the firecracker process itself* exited successfully, not whether the
*release inside it* did. A release that crashes but where init still
manages to call `reboot(RB_POWER_OFF)` afterwards (which it always does -
see `power_off` in init/src/main.rs, deliberately unconditional so the VM
never hangs) will currently look identical, from node-agent's point of
view, to a clean shutdown: both are "the firecracker process exited
0." The init's exit-status log line (§1a) is what makes that
distinguishable at all - but only once something is actually reading the
console stream (§1a's open gap).

## 2. What's in this component

```
init/       - PID 1 for the guest (Rust, static musl binary)
kernel/     - reproducible vmlinux build (pinned source, Firecracker's own reference config)
busybox/    - reproducible single static BusyBox binary (provides /bin/sh)
rootfs/     - assembles init + busybox + an erlang-shipment into an ext4 image
verify/     - image-size check (always runs) and boot-time check (needs /dev/kvm)
```

Every build step that produces a binary artifact (kernel, busybox, init)
is a pinned Docker build: same Debian base *by digest* (not a tag that
can be repointed), same source tarball *by version + published
checksum*, same toolchain version. `rootfs/build-rootfs.sh` itself isn't
dockerized - it just shells out to `mkfs.ext4 -d`, already on any Linux
CI box, and dockerizing a single well-known CLI invocation would be
overhead without adding real reproducibility.

### 2a. Why exec entrypoint.sh instead of reimplementing ERTS startup

See the module doc comment in `init/src/main.rs`: gleam's
`entrypoint.sh` (locating `erts-<vsn>/bin/erlexec`, building `-boot`
args) is Gleam's format to own and can change across OTP/Gleam versions.
Running it as-is costs one statically-linked shell (BusyBox `ash`) in
exchange for not silently drifting out of sync with a format this
component doesn't control. The task brief itself frames "no shell at
all" as something "worth considering," not mandatory - this was a
deliberate call in the other direction, for this specific reason.

### 2b. Why BusyBox is built once, exposed two ways

`busybox/Dockerfile` builds one static binary with every applet BusyBox
ships (`defconfig`) - not a hand-trimmed config, which would need
testing this environment couldn't do (§5) to be confident it didn't
break something the vendored `entrypoint.sh` relies on. The size/attack-
surface tradeoff the task brief asks for ("no shell at all... may be
more than you need... consider a debug variant") is instead applied at
the *rootfs-staging* layer: the production image symlinks only
`/bin/sh -> busybox` (§2a's one required use), while `--debug` runs
`busybox --install` for the full applet set. One reproducible build,
two exposure levels - see `rootfs/build-rootfs.sh`.

**Important**: the debug variant doesn't change `init`'s own behavior at
all - it never auto-falls-back to a shell on release crash (that would
mean *never* powering off a broken VM automatically, the "Init crash
handling" gotcha the task brief calls out). An operator reaches the
debug shell by deliberately overriding `boot_args` to `init=/bin/sh` for
a one-off troubleshooting session against `rootfs-debug.ext4`, not
through any runtime decision this component makes on its own.

### 2c. `/sbin/init`, not `/init`

node-agent's boot_args carries no `init=` override, so the kernel falls
back to its default real-root search order (`/sbin/init`, `/etc/init`,
`/bin/init`, `/bin/sh` - `/init` specifically is the initramfs-only
convention, and this image has no initramfs, booting straight off the
ext4 root drive). `rootfs/build-rootfs.sh` places the compiled init at
`/sbin/init` for that reason, with a harmless `/init -> sbin/init`
symlink alongside it for clarity/defense-in-depth.

## 3. Reproducibility: what's pinned and where

| Input | Pin | Where |
|---|---|---|
| Debian base image | digest `sha256:882008...` (not a tag) | every `Dockerfile` here |
| Linux kernel source | `6.1.187`, sha256 from kernel.org's published `sha256sums.asc` | `kernel/build.sh` |
| Firecracker reference kernel config | `firecracker-microvm/firecracker` tag `v1.17.0`, verified by git blob sha after fetch | `kernel/reference-configs/` |
| Rust toolchain | `1.98.1` via rustup, `x86_64-unknown-linux-musl` target | `init/Dockerfile` |
| BusyBox source | `1.38.0`, sha256 computed from the fetched tarball (busybox.net doesn't consistently publish a signed checksums file - see the Dockerfile's own comment on this) | `busybox/Dockerfile` |
| Firecracker binary (verification only, not shipped) | `v1.17.0`, sha256 from their own release asset | `verify/boot-time-test.sh` |

Bumping any of these is a one- or two-line change in the file listed,
each with a comment pointing at where to get the new checksum from - not
a hunt through the Dockerfiles.

## 4. Size and boot-time targets

- **<50MB base image**: `verify/check-image-size.sh` checks this on
  every CI run, unconditionally - a real, always-on regression gate, not
  a one-time manual check. `rootfs/build-rootfs.sh` sizes the ext4 image
  itself close to actual staged content (content size + 25% + 8MB floor)
  rather than a fixed generous size, so the check reflects the image's
  real footprint.
- **<300ms boot**: `verify/boot-time-test.sh` measures wall-clock from
  the `InstanceStart` API call to init's own first console log line,
  over 5 runs (plus a discarded warm-up), asserting the *median*. This
  measures kernel-boot-through-init, not full BEAM/ERTS/application
  readiness - the task brief itself flags ERTS startup as possibly the
  tighter constraint, and that's a separate number worth measuring
  end-to-end once "Implement erlang-shipment build orchestration" lands
  a real release build path (§6).

## 5. What was and wasn't verified in this development session

**Verified for real:**
- The kernel config fetched from Firecracker's repo matches its recorded
  git blob sha exactly (`git hash-object` against the downloaded file -
  see kernel/reference-configs/README.md).
- Every pinned checksum in §3 (kernel source, Firecracker release
  binary) was fetched from each project's own published checksum file at
  the time of pinning, not invented.
- `image-pipeline/init`'s `Cargo.lock` was generated for real
  (`cargo generate-lockfile`), pinning `libc` to `0.2.189` - matching
  node-agent's own pin, for consistency across the two Rust components
  that will eventually run on the same host.

**Not verified here, and why:**
- **Any of the three Docker builds actually succeeding** (kernel
  compiling, BusyBox compiling against musl, init cross-compiling) - no
  Docker daemon running in this environment. `init/src/main.rs`'s use of
  `libc` crate APIs (`mount`, `waitpid`, `reboot`, the `WIFEXITED`-family
  status-decoding functions) is standard and well-precedented for a
  minimal-init use case, but wasn't compiled against the actual musl
  target here - `.github/workflows/image-pipeline.yml` is what actually
  compiles it, on every push.
- **A real microVM boot, at all** - no `/dev/kvm` here, same limitation
  node-agent's own docs recorded for the same reason (see
  `node-agent/docs/design.md` §5). The 300ms/50MB targets are asserted by
  `verify/*.sh` scripts that are real and runnable, but only actually ran
  against a real kernel/rootfs/firecracker triple in CI, not in this
  session directly.
- **The full stdout/stderr path end-to-end** (guest -> ttyS0 -> host) -
  blocked on §1a's node-agent-side gap regardless of KVM access.

**Before relying on this in production**: confirm the CI workflow's
actual boot-time numbers (not just that the check passed - the margin
matters, since ERTS/BEAM startup on top of this 300ms budget is real
additional time the deployed application will need before it's actually
serving anything), and land the §1a node-agent fix before assuming
console output is observable anywhere.

## 6. Dependencies and follow-ups

- **Blocked on nothing to merge** - `RELEASE_DIR` is a plain directory
  input to `rootfs/build-rootfs.sh`, not a dependency on
  "Implement erlang-shipment build orchestration" landing first. This
  pipeline's own CI workflow produces a real one itself
  (`gleam export erlang-shipment` against `control-plane/`, the only
  real Gleam app in this repo, using the exact OTP/gleam versions
  `control-plane.yml`'s own CI already pins) purely to have a real,
  non-fake payload to build and boot-test against end to end.
- **Concrete follow-up, not vague**: land §1a's node-agent fix
  (`Stdio::piped()` or a per-VM log file in `process.rs`, plus something
  to read/forward it) before depending on VM console output being
  observable in production.
- **Depended on by**: "Implement standard (cold) deploy flow
  end-to-end" and everything else needing a real bootable image - see
  the task brief's own dependency list. Nothing was blocking on this
  actively in progress at the time of writing.
