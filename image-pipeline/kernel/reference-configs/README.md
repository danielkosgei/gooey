# Reference kernel config

`microvm-kernel-ci-x86_64-6.1.config` is Firecracker's own reference
guest kernel config for the 6.1 line, fetched unmodified from their
repo (per the task brief: "Firecracker's docs/repo ship a reference
`.config` for exactly this use case - start there rather than from
scratch").

- Source: `resources/guest_configs/microvm-kernel-ci-x86_64-6.1.config`
  in [firecracker-microvm/firecracker](https://github.com/firecracker-microvm/firecracker)
- Pinned ref: tag `v1.17.0`
- Git blob sha: `406c9298d72ebb3de9727e744f178e423cee6d7b` - verify with
  `git hash-object microvm-kernel-ci-x86_64-6.1.config` after any
  re-fetch, so a re-pin is a deliberate, checked action, not a silent
  drift.

## Why used as-is, with no further trimming

This is already what Firecracker's own CI boots real guests with, and
it's already built for exactly this use case:

- `# CONFIG_MODULES is not set` - everything needed is built in, no
  `modprobe`/module loading machinery needed at all.
- `# CONFIG_DEBUG_INFO_NONE=y`, `# CONFIG_IKCONFIG is not set`,
  `# CONFIG_FTRACE is not set`, `# CONFIG_KGDB is not set` - no debug/
  tracing bloat.
- `CONFIG_DEVTMPFS_MOUNT=y` - `/dev` is usable before init even runs.
- `CONFIG_IP_PNP=y` - parses the kernel-cmdline static IP config
  node-agent already sends (`ip=<addr>::<gw>:<mask>::eth0:off` - see
  `node-agent/src/vm_manager.rs`'s `configure_and_start`), so the guest
  needs no DHCP client or other userspace network setup.
- `CONFIG_VIRTIO_BLK=y`, `CONFIG_VIRTIO_NET=y`, `CONFIG_VIRTIO_PCI=y` -
  matches Firecracker's virtio-over-PCI device model.
- `CONFIG_SERIAL_8250=y` + `CONFIG_SERIAL_8250_CONSOLE=y` - the
  `console=ttyS0` boot arg node-agent already sends works out of the
  box.
- `CONFIG_EXT4_FS=y` - reads the ext4 rootfs image `rootfs/` builds.
- `CONFIG_ACPI=y` - required for a clean guest-initiated poweroff
  (`reboot(RB_POWER_OFF)`, see `init/src/main.rs`) to actually signal
  Firecracker's VMM to exit, rather than hanging pid 1 with nothing
  left supervising it.

Re-verified independently against this exact file (see
`kernel/reference-configs/README.md`'s own grep-ability - these aren't
just quoted from Firecracker's docs, they're `grep`ed out of the
checked-in file itself):

```
grep -E 'CONFIG_(IP_PNP|DEVTMPFS|EXT4_FS|VIRTIO_(BLK|NET|PCI)|SERIAL_8250|MODULES|ACPI)\b' \
  microvm-kernel-ci-x86_64-6.1.config
```

If a future change ever needs to remove or add something, do it as an
explicit, commented `scripts/config --disable/--enable CONFIG_X` step
in `../Dockerfile` (where `make olddefconfig` already runs) with a
one-line reason - not by hand-editing this file, so the diff against
Firecracker's own upstream config stays visible.

## Change on top of the upstream config

`CONFIG_CRYPTO_MANAGER_DISABLE_TESTS` is enabled via `scripts/config`
in `../Dockerfile` (Firecracker's own file ships it unset). Found via
real boot-time profiling, not guessed: `crypto_algapi_init` alone was
87ms of a 311ms total boot (53% of all initcall time combined) - see
`../../docs/design.md` #4 for the full profiling trail. This is a
fixed-purpose appliance image built from a pinned, checksummed source
tree, so there's no untrusted/swappable crypto implementation here for
self-tests to be guarding against.
