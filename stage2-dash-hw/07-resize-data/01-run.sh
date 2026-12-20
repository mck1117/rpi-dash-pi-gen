#!/bin/bash -e

# Grow the data partition (/data, the last one) to fill the eMMC on first boot.
#
# The image's data partition is small (DATA_SIZE_MB in config); the root partition before it
# is a fixed size and never grows. Stock Raspberry Pi OS grows root from the initramfs
# (raspberrypi-sys-mods' local-premount/resize_early, triggered by "resize" in cmdline.txt);
# there's no initramfs here, and rpi-resize.service itself is only /usr/bin/true.
#
#   resize-data.service   On a boot whose cmdline has "resize" (only the first, as shipped),
#                         grow the last partition with sfdisk, tell the kernel with partx and
#                         grow ext4 online with resize2fs, all while /data is mounted. It then
#                         strips "resize" from cmdline.txt so later boots skip it.
#
# sfdisk keeps the partitions' names, which cmdline.txt and fstab find them by, and moves the backup
# GPT to the end of the eMMC (in the image it's at the end of the image).
#
# Only after flashing: dash-update leaves "resize" out of the cmdline.txt it installs.
#
# rpi-resize.service (raspberrypi-sys-mods) is masked: it's stock's first-boot counterpart, and
# although it never runs here (systemd never sees a first boot), its Wants= still starts
# systemd-growfs-root.service at every boot, which fails on the overlay root.

install -m 755 files/resize-data.sh "${ROOTFS_DIR}/usr/local/sbin/"
install -m 644 files/resize-data.service "${ROOTFS_DIR}/etc/systemd/system/"

on_chroot << EOF
    systemctl enable resize-data.service
    systemctl mask rpi-resize.service
EOF
