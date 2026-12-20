#!/bin/bash -e

# A/B updates. files/dash-update explains the scheme; the partitions are made by
# export-image/prerun.sh, and the update files by export-image/06-dash-update.
#
#   dash-update                   Installs an update to the other slot, restarts into it on trial,
#                                 and keeps or undoes it
#   dash-update.socket            /run/dash-update.sock, for the dash's web server (cm5-dash-app),
#   dash-update@.service          which runs as pi, without root: one "dash-update serve" for each
#                                 connection. The socket existing is how it knows the system can
#                                 be updated.
#   dash-update-confirm.service   At boot, after an update: the trial's 60 s health check
#
# A system that hangs on trial is reset by the hardware watchdog (Raspberry Pi OS turns on systemd's
# RuntimeWatchdogSec), and one that panics by panic= in cmdline.txt; either way the bootloader
# then starts the old slot.

install -m 755 files/dash-update "${ROOTFS_DIR}/usr/local/sbin/"
install -m 644 files/dash-update.socket "${ROOTFS_DIR}/etc/systemd/system/"
install -m 644 files/dash-update@.service "${ROOTFS_DIR}/etc/systemd/system/"
install -m 644 files/dash-update-confirm.service "${ROOTFS_DIR}/etc/systemd/system/"

on_chroot << EOF
    systemctl enable dash-update.socket dash-update-confirm.service
EOF
