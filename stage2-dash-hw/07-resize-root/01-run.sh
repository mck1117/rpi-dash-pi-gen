#!/bin/bash -e

# Grow the root partition to fill the disk on first boot, without an initramfs.
#
# Stock Raspberry Pi OS grows the partition from the initramfs (raspberrypi-sys-mods'
# local-premount/resize_early, triggered by "resize" in cmdline.txt). config.txt here leaves
# auto_initramfs off to save boot time, so that script never runs: rpi-resize.service itself is
# only /usr/bin/true, and systemd-growfs-root can only grow ext4 up to the partition's end.
#
#   resize-root.service   On a boot whose cmdline has "resize" (only the first, as shipped),
#                         grow the last partition with sfdisk, tell the kernel with partx and
#                         grow ext4 online with resize2fs, all while / is mounted. It then
#                         strips "resize" from cmdline.txt so later boots skip it.
#
# sfdisk keeps the MBR disk ID, so the PARTUUIDs in cmdline.txt and fstab stay valid.

install -m 755 files/resize-root.sh "${ROOTFS_DIR}/usr/local/sbin/"
install -m 644 files/resize-root.service "${ROOTFS_DIR}/etc/systemd/system/"

on_chroot << EOF
    systemctl enable resize-root.service
EOF
