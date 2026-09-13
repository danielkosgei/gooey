# Top-level orchestration for the rootfs/kernel image pipeline.
#
# Typical flow:
#   make init kernel busybox erts-drive
#   RELEASE_DIR=../control-plane/build/erlang-shipment make rootfs
#   make verify-size        # checks both rootfs.ext4 and erts-drive.ext4
#   make verify-boot        # needs /dev/kvm - see verify/boot-time-test.sh
#   make profile-boot       # if verify-boot is over target - see verify/profile-boot.sh
#   make profile-initcalls  # if profile-boot points at the kernel's own boot
#
# Or just `make all` with RELEASE_DIR set.
#
# rootfs.ext4 (per-deployment: busybox + init + one release) and
# erts-drive.ext4 (the shared Erlang/OTP runtime, the same bytes for
# every deployed app) are two separate images built and shipped
# separately - see docs/design.md §2e for why, and
# node-agent/src/vm_manager.rs for how a VM ends up with both attached.

SHELL := /usr/bin/env bash
OUT_DIR := $(CURDIR)/out

.PHONY: all init kernel busybox erlang erts-drive rootfs rootfs-debug verify-size verify-boot profile-boot profile-initcalls clean

all: init kernel busybox erts-drive rootfs verify-size

init:
	OUT_DIR=$(OUT_DIR) ./init/build.sh

kernel:
	OUT_DIR=$(OUT_DIR) ./kernel/build.sh

busybox:
	OUT_DIR=$(OUT_DIR) ./busybox/build.sh

erlang:
	OUT_DIR=$(OUT_DIR) ./erlang/build.sh

erts-drive: erlang
	OUT_DIR=$(OUT_DIR) ./rootfs/build-erts-drive.sh

rootfs: init busybox erlang
	OUT_DIR=$(OUT_DIR) RELEASE_DIR=$(RELEASE_DIR) ./rootfs/build-rootfs.sh

rootfs-debug: init busybox erlang
	OUT_DIR=$(OUT_DIR) RELEASE_DIR=$(RELEASE_DIR) ./rootfs/build-rootfs.sh --debug

verify-size:
	./verify/check-image-size.sh $(OUT_DIR)/rootfs.ext4
	./verify/check-image-size.sh $(OUT_DIR)/erts-drive.ext4

verify-boot:
	OUT_DIR=$(OUT_DIR) ./verify/boot-time-test.sh

profile-boot:
	OUT_DIR=$(OUT_DIR) ./verify/profile-boot.sh

profile-initcalls:
	OUT_DIR=$(OUT_DIR) ./verify/profile-initcalls.sh

clean:
	rm -rf $(OUT_DIR)
