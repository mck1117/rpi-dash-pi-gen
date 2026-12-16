#!/bin/bash -e

# Last step of the stage, the same as stage2-dash-hw's: drop apt's package lists and caches
# (~280MB: lists, pkgcache.bin, srcpkgcache.bin) before export-image measures this root
# filesystem to size the image's root partition. export-image deletes them from the image
# anyway, so counting them only made the partition (and its 20% margin) bigger.
#
# export-image still runs apt-get update and dist-upgrade inside the image before deleting them
# again, so that transient ~300MB (plus any upgrades) has to fit in the partition's margin
# (20% + 200MiB, ~400MiB here). A build failing there with "No space left on device" means the
# margin needs raising (ROOT_MARGIN in export-image/prerun.sh).
#
# Image builds only: on a live Pi (apply-on-pi.sh, ROOTFS_DIR empty) there's no image to size,
# and deleting the lists would just make the next apt install fail until "apt update".
[ -n "${ROOTFS_DIR}" ] || exit 0

on_chroot << CHROOT
	apt-get clean
CHROOT
find "${ROOTFS_DIR}/var/lib/apt/lists/" -type f -delete
rm -f "${ROOTFS_DIR}"/var/cache/apt/{pkgcache,srcpkgcache}.bin
