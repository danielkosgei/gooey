# Top-level orchestration for the rootfs/kernel image pipeline.
#
# Typical flow:
#   make init kernel busybox erlang
#   RELEASE_DIR=../control-plane/build/erlang-shipment make rootfs
#   make verify-size
#   make verify-boot        # needs /dev/kvm - see verify/boot-time-test.sh
#   make profile-boot       # if verify-boot is over target - see verify/profile-boot.sh
#   make profile-initcalls  # if profile-boot points at the kernel's own boot
#
# Or just `make all` with RELEASE_DIR set.

SHELL := /usr/bin/env bash
OUT_DIR := $(CURDIR)/out

.PHONY: all init kernel busybox erlang rootfs rootfs-debug verify-size verify-boot profile-boot profile-initcalls clean

all: init kernel busybox erlang rootfs verify-size

init:
	OUT_DIR=$(OUT_DIR) ./init/build.sh

kernel:
	OUT_DIR=$(OUT_DIR) ./kernel/build.sh

busybox:
	OUT_DIR=$(OUT_DIR) ./busybox/build.sh

erlang:
	OUT_DIR=$(OUT_DIR) ./erlang/build.sh

rootfs: init busybox erlang
	OUT_DIR=$(OUT_DIR) RELEASE_DIR=$(RELEASE_DIR) ./rootfs/build-rootfs.sh

rootfs-debug: init busybox erlang
	OUT_DIR=$(OUT_DIR) RELEASE_DIR=$(RELEASE_DIR) ./rootfs/build-rootfs.sh --debug

verify-size:
	./verify/check-image-size.sh $(OUT_DIR)/rootfs.ext4

verify-boot:
	OUT_DIR=$(OUT_DIR) ./verify/boot-time-test.sh

profile-boot:
	OUT_DIR=$(OUT_DIR) ./verify/profile-boot.sh

profile-initcalls:
	OUT_DIR=$(OUT_DIR) ./verify/profile-initcalls.sh

clean:
	rm -rf $(OUT_DIR)
