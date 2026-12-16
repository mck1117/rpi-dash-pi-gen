#!/bin/bash -e

install -m 644 files/80-can.network "${ROOTFS_DIR}/etc/systemd/network/"
install -m 644 files/80-can-hotplug.rules "${ROOTFS_DIR}/etc/udev/rules.d/"

# slcan0: the STM32 CAN bridge on /dev/ttyAMA2 (see the unit for why it isn't a udev rule)
install -m 644 files/slcan.service "${ROOTFS_DIR}/etc/systemd/system/"

# Manual tool: bootloader / flash the STM32 bridge (stops and restarts slcan.service itself)
install -m 755 files/init_stm32.sh "${ROOTFS_DIR}/usr/local/sbin/"

on_chroot << EOF
    systemctl enable systemd-networkd
    systemctl enable slcan.service

    systemctl disable NetworkManager-wait-online.service
EOF
