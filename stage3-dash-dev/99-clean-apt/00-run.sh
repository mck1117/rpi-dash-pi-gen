#!/bin/bash -e

# Last step of the stage, the same as stage2-dash-hw's: drop apt's package lists and caches
# (lists, pkgcache.bin, srcpkgcache.bin) before export-image measures this root filesystem. With
# ROOT_SIZE_MB set (config) the root partition is a fixed size and the measurement only checks
# the contents fit, with room for export-image's own apt-get update and dist-upgrade inside the
# image; with it unset (stock sizing) counting them would make the partition bigger.
#
# Image builds only: on a live Pi (apply-on-pi.sh, ROOTFS_DIR empty) there's no image to size,
# and deleting the lists would just make the next apt install fail until "apt update".
[ -n "${ROOTFS_DIR}" ] || exit 0

on_chroot << CHROOT
	apt-get clean
CHROOT
find "${ROOTFS_DIR}/var/lib/apt/lists/" -type f -delete
rm -f "${ROOTFS_DIR}"/var/cache/apt/{pkgcache,srcpkgcache}.bin
