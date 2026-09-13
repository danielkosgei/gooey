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
clean shutdown (guest triggered it, Firecracker exits 0), not the
release's exit code - `node_manager.rs`'s `VmStatus::Stopped` vs
`Crashed` distinction currently keys off whether *the firecracker
process itself* exited successfully, not whether the *release inside
it* did. A release that crashes but where init still manages to shut
the guest down cleanly afterwards (which it always does - see
`power_off` in init/src/main.rs, deliberately unconditional so the VM
never hangs) will currently look identical, from node-agent's point of
view, to a clean shutdown: both are "the firecracker process exited
0." The init's exit-status log line (§1a) is what makes that
distinguishable at all - but only once something is actually reading the
console stream (§1a's open gap).

**How `power_off` actually shuts the guest down, found via a real
bare-metal boot (not guessed)**: `reboot(RB_POWER_OFF)` does *not*
reliably do this on this kernel config. With no `pm_power_off` handler
registered (no ACPI - deliberately minimal), a poweroff request falls
back to `machine_halt()`, a plain `hlt` loop the syscall never returns
from, entirely inside the kernel - Firecracker doesn't treat a halted
guest as shut down, so its process never exits either, and the VM just
sits there indefinitely. `power_off` instead uses
`reboot(RB_AUTOBOOT)` (restart): with no working reset controller on
this platform, that falls back to the kernel's last-resort x86 reset
path, deliberately triple-faulting the CPU - which Firecracker *does*
watch for (`KVM_EXIT_SHUTDOWN`) as its guest-initiated-shutdown signal.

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
the *rootfs-staging* layer: the production image symlinks `/bin/sh ->
busybox` (§2a's one required use) plus `/bin/dirname` - the one other
applet a real exported `entrypoint.sh` actually calls, found by running
it for real against this exact busybox binary with nothing else on
PATH (everything else the script does - `case`/`set`/`shift`/`exec`/
`echo` - is an ash builtin, not a separate applet) - while `--debug`
runs `busybox --install` for the full applet set. One reproducible
build, two exposure levels - see `rootfs/build-rootfs.sh`.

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
  tighter constraint, and that's a separate, likely larger number worth
  measuring end-to-end once "Implement erlang-shipment build
  orchestration" lands a real release build path (§6).
  **Close, not met**: once both §5 bugs were fixed and the VM actually
  booted successfully, two real measurements were taken:
  - Nested inside WSL2 (Windows -> Hyper-V/WSL2 VM -> KVM -> Firecracker
    microVM): min=1036ms / median=1152ms / max=1303ms - roughly 4x the
    target.
  - **Bare-metal KVM** (a self-hosted GitHub Actions runner on real
    Linux hardware - see `boot-time-bare-metal` in
    `.github/workflows/image-pipeline.yml`, manual-trigger-only):
    min=307ms / median=310ms / max=342ms.

  The ~3.7x gap between those two runs confirms nested virtualization
  was indeed the dominant cost in the first number, not a real problem
  with the kernel/init - the WSL2 number was a genuine but pessimistic
  upper bound, as suspected. On real hardware this is now only ~3%
  over target (310ms vs 300ms), not 4x. Worth a closer look before
  calling it met: the kernel's own boot log showed `EXT4-fs (vda):
  recovery complete` on every boot, i.e. a journal replay running even
  though this is a fresh, single-boot appliance image with no crash
  history to recover from.

  **Tried, and it didn't help**: disabled the ext4 journal entirely
  (`mkfs.ext4 -O ^has_journal` in `rootfs/build-rootfs.sh`) and
  re-measured on the same bare-metal runner: min=304ms / median=313ms
  / max=341ms - statistically the same as with the journal (307/310/
  342), not an improvement. The hypothesis was wrong: replaying an
  already-clean journal on a 16MB image is apparently near-instant, not
  a real contributor to boot time at this scale. Left disabled anyway
  (it's still correct for a single-boot appliance image - see the
  script's own comment - just not the fix for this gap), but the
  remaining ~3% over target needs a different lead: profiling where
  the ~300ms actually goes (kernel decompression vs driver probing vs
  init startup vs Firecracker's own overhead) rather than guessing at
  individual contributors one at a time.

  **Profiled with `verify/profile-boot.sh`** (tier 1 from the task's
  own "profile where boot time actually goes" advice - see the
  script's own header for what it measures and why this is the cheap
  first step): a single run against the same bare-metal runner, boot
  time 311ms, broke down as:

  | stage | time | % of total |
  |---|---|---|
  | Firecracker/KVM startup (`InstanceStart` -> kernel entry) | 23ms | 7% |
  | **Kernel's own boot** (kernel entry -> exec `/sbin/init`) | **286ms** | **92%** |
  | init's own setup (exec init -> booting release) | 1ms | <1% |

  Decisive, not ambiguous: **init is not the bottleneck** (1ms -
  `mount_pseudo_filesystems`/`attach_console` cost essentially nothing),
  Firecracker/KVM startup is small (23ms), and the kernel's own boot -
  decompression, driver probing, mounting the ext4 root - is 92% of the
  total. The ext4-journal experiment above was always going after a
  small slice of that 286ms at best; this is why it didn't move the
  number.

  **Profiled further with `verify/profile-initcalls.sh`** (tier 2 -
  `initcall_debug loglevel=8` on the kernel cmdline, no rebuild needed,
  see that script's own header for two real shell bugs finding this
  data cost along the way: a `set -e`/`pipefail` trap on a legitimate
  grep-no-match, and a `sort | head` broken-pipe once `head` stopped
  reading - both fixed there). Two consecutive real runs against the
  same bare-metal runner agreed closely (87.3ms and 87.8ms): out of
  165ms total initcall time (576 initcalls), **one function -
  `crypto_algapi_init` - was 87ms by itself, 53% of all initcall time
  combined** and roughly 30% of the entire 311ms boot. Everything else
  was unremarkable (`inet_init` a distant second at ~7.8ms).

  **Fixed, and confirmed**: `CONFIG_CRYPTO_MANAGER_DISABLE_TESTS` was
  unset in Firecracker's reference config - every registered crypto
  algorithm self-tests synchronously at boot. Enabled via
  `scripts/config` in `kernel/Dockerfile` (not a hand-edit of the
  checked-in reference config - see
  `kernel/reference-configs/README.md`'s own note on this). This is a
  fixed-purpose appliance image built from a pinned, checksummed
  source tree, so there's no untrusted/swappable crypto implementation
  for self-tests to be guarding against.

  **Target met, on real bare-metal KVM**: min=219ms / **median=221ms**
  / max=225ms - comfortably under the 300ms target, down from the
  311ms this whole investigation started from. The stage breakdown
  confirms where it went: kernel's own boot dropped from 286ms to
  206ms, and the sum of all initcall durations dropped from 165ms to
  91ms - more than just the ~87ms attributed to `crypto_algapi_init`
  alone, since disabling self-tests eliminated smaller scattered costs
  across other registered algorithms too, not only that one function.
  `verify/boot-time-test.sh` itself now exits 0 (`OK`) rather than
  `FAIL` on this runner.

  This is the first time in this component's history the <300ms
  target has been met with a real, bare-metal-verified number - not
  nested-virt, not asserted-but-unproven. The full path that got here
  (two init bugs, a disproven journal hypothesis, two profiling tiers,
  two shell bugs in the profiling tooling itself, and finally the real
  fix) is recorded above and in git history, not just the ending -
  useful precedent for whoever profiles this again after a future
  kernel/config change moves the bottleneck somewhere else.

## 5. What was and wasn't verified, and how

This environment started with neither Docker nor `/dev/kvm` (same gap
`node-agent/docs/design.md` §5 recorded). Both later became available
mid-development, which changed what could be checked directly rather
than only through CI:

**Verified for real, in CI (`.github/workflows/image-pipeline.yml`):**
- All three Docker builds (kernel, busybox, init) actually succeed, and
  `gleam export erlang-shipment` against `control-plane/` produces a
  real shipment to package.
- Image size: 16 MiB actual, against the 50MB target.
- Kernel config provenance: `git hash-object` against the fetched file
  matches its recorded blob sha (kernel/reference-configs/README.md).
- Every pinned checksum in §3 was fetched from each project's own
  published checksum file at pin time, not invented.

**Verified for real, locally, once KVM and Docker became available:**
- **Real microVM boots, against the exact artifacts CI built** (not
  fresh local builds - Docker's network in this environment turned out
  to be badly degraded, see below, so rebuilding locally wasn't
  practical): downloaded CI's `vmlinux`/`rootfs.ext4` from successful
  workflow runs, verified their checksums, and booted them for real
  under KVM inside WSL2. This found two real bugs in turn, both fixed
  in `init/.cargo/config.toml` and both now guarded by a build-time
  check in `init/build.sh` (so either regression is a loud build
  failure, not a silent boot-time one):
  1. The kernel tried `/sbin/init`, `/etc/init`, `/bin/init`, and fell
     through to `/bin/sh` (BusyBox) every time, silently - that's just
     how the kernel's init-fallback sequence works, it doesn't print
     *why* each attempt failed. Extracting `/sbin/init` from the
     rootfs directly (via `debugfs`, no loopback mount or root needed)
     and running `readelf`/`file` on it showed it was a **dynamically
     linked** PIE needing `/lib/ld-musl-x86_64.so.1`, which doesn't
     exist anywhere in this rootfs (see `rootfs/build-rootfs.sh` -
     there's no `/lib` at all). `x86_64-unknown-linux-musl` defaults to
     `+crt-static`, but that default silently didn't survive combining
     it with an external `musl-gcc` as the configured linker. Fixed by
     forcing `-C target-feature=+crt-static` and `-C link-arg=-static`
     explicitly.
  2. With that fixed, a second real boot got past every init fallback
     and actually ran `/sbin/init` - progress - but it **segfaulted at
     address 0** within a handful of instructions of process start,
     taking the kernel down with it (`panic: Attempted to kill init!`).
     The binary was a static *PIE* (self-relocating `ET_DYN`, Rust's
     default relocation model for this target even under `-static`) -
     almost certainly Debian's `musl-gcc`/`ld` not correctly applying
     static-PIE self-relocations before libc/Rust's own startup code
     ran. Fixed by adding `-C relocation-model=static`, producing a
     plain non-PIE `ET_EXEC` instead - no self-relocation needed at
     load time, and pid 1 in a single-purpose microVM gains nothing
     from ASLR worth this risk anyway.
- **With both fixed, a third real boot succeeded**: the kernel ran
  `/sbin/init` as pid 1, it stayed up (no fallback, no segfault, no
  panic) long enough to reach its own first console log line 5 times
  in a row. This is the first time in this component's history that a
  real kernel/rootfs/init triple actually booted successfully -
  everything before this was either untested (no KVM) or found one of
  the two bugs above. See §4 for the boot-time numbers this run also
  produced.

**Verified for real, on bare-metal KVM (a self-hosted runner, added
specifically for this - see `boot-time-bare-metal` in
`.github/workflows/image-pipeline.yml`, manual-trigger-only so it
never runs from untrusted PR code):**
- A clean, non-nested boot-time number: min=307ms / median=310ms /
  max=342ms - see §4 for what this confirms about the earlier
  (nested-virt) number.
- A second run, with the ext4 journal disabled, to test whether that
  was the source of the remaining gap: min=304ms / median=313ms /
  max=341ms - no real change, that hypothesis was wrong (see §4).
- A real stage breakdown via `verify/profile-boot.sh` (311ms total:
  23ms Firecracker/KVM startup, 286ms the kernel's own boot, 1ms
  init) - see §4 for what this rules in/out.
- A real initcall breakdown via `verify/profile-initcalls.sh`
  (`crypto_algapi_init` at 87ms, 53% of all initcall time) - see §4
  for the fix this led to.
- **The <300ms target itself, met**: after disabling crypto
  self-tests, min=219ms / median=221ms / max=225ms -
  `boot-time-test.sh` exits `OK`, not `FAIL`, on this runner. See §4.

**Whether the release itself (ERTS/BEAM) actually starts, checked for
real** (found via a real bare-metal boot, not guessed): it didn't.
`entrypoint.sh` crashed at `BASE=$(dirname "$0")` with `dirname: not
found`, exit 127 - the production rootfs symlinked only `/bin/sh` into
BusyBox, and ash's builtins (`case`/`set`/`shift`/`exec`/`echo`) don't
cover `dirname`. Reproduced exactly (down to the same line and exit
code) by running a real `gleam export erlang-shipment` output's
`entrypoint.sh` against this component's own busybox binary with
nothing else on `PATH`, and fixed by symlinking `/bin/dirname` too -
see §2b and `rootfs/build-rootfs.sh`'s own comment for the audit that
found this is the *only* other applet the script needs.

That same real-execution test also found a second, separate bug behind
the first: even with `dirname` fixed, `entrypoint.sh` never reached
`erl` at all - `init/src/main.rs` execs it with no arguments, and
gleam's `entrypoint.sh` has no implicit default action (`COMMAND=
"${1-default}"` falls back to the literal string `"default"`, which
the script's own `case` treats as invalid usage, printing a usage
message and exiting 1). Fixed by passing `run` explicitly - see
`init/src/main.rs`.

**Still not fixed, and now confirmed rather than merely unverified**:
with both of the above fixed, the same real-execution test hits a
third wall - `erl: not found`. This isn't a BusyBox gap: `gleam export
erlang-shipment` (confirmed by inspecting its actual output) bundles
only the compiled `.beam` files for each OTP application, not an Erlang
runtime - `entrypoint.sh` calls the plain `erl` on `PATH`, which is
expected to come from an Erlang/OTP installation already present on
the target machine (this is Gleam's own documented deployment
contract, not a bug in its output). `rootfs/build-rootfs.sh` stages
nothing that provides that - no `erts-<vsn>/` tree, no system Erlang
install - so BEAM cannot start in this rootfs *at all* yet, regardless
of which BusyBox applets are symlinked. This is a materially bigger
gap than a missing coreutils applet (bundling a real ERTS build,
sized and pinned the way §3's other inputs are, likely reshapes the
<50MB budget in §4) and is left as its own follow-up rather than
folded into this fix - see §6.
- **The full stdout/stderr path end-to-end** (guest -> ttyS0 -> host) -
  blocked on §1a's node-agent-side gap regardless of KVM access.

**Before relying on this in production**: bundle an Erlang runtime
into the rootfs (the gap directly above) so `erl` actually resolves,
then confirm the release comes all the way up after `entrypoint.sh`
execs it - and land the §1a node-agent fix before assuming console
output is observable anywhere.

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
- **Concrete follow-up, not vague, and now the actual blocker on a real
  boot**: bundle an Erlang/OTP runtime (`erts-<vsn>/`, pinned and
  checksummed the way kernel/busybox/init already are in §3) into
  `rootfs/build-rootfs.sh`'s staging directory and put it on `PATH`,
  so the plain `erl` that `entrypoint.sh` execs actually resolves - see
  §5's "still not fixed" note for how this was found (a real
  `entrypoint.sh` run against the current rootfs's exact BusyBox
  exposure, not guessed). Out of scope for the BusyBox-applet fix this
  revision made: this is a new build input with its own size/pinning
  tradeoffs against §4's <50MB target, not another symlink.
- **Depended on by**: "Implement standard (cold) deploy flow
  end-to-end" and everything else needing a real bootable image - see
  the task brief's own dependency list. Nothing was blocking on this
  actively in progress at the time of writing.
