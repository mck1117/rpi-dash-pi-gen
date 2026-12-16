#!/bin/bash -e

install -m 644 files/80-can.network "${ROOTFS_DIR}/etc/systemd/network/"
install -m 644 files/80-can-hotplug.rules "${ROOTFS_DIR}/etc/udev/rules.d/"

# slcan0: the STM32 CAN bridge on /dev/ttyAMA2 (see the unit for why it isn't a udev rule)
install -m 644 files/slcan.service "${ROOTFS_DIR}/etc/systemd/system/"

on_chroot << EOF
    systemctl enable systemd-networkd
    systemctl enable slcan.service

    systemctl disable NetworkManager-wait-online.service
EOF
