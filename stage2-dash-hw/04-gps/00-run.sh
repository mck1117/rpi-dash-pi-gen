#!/bin/bash -e

# The GPS receiver (u-blox MAX-M10S, /dev/gps-internal) and system time from it.
#
#   configure_gps.py              Configures the receiver before every gpsd start (UBX output,
#                                 GPS + Galileo + SBAS, rated nav rate), in a few seconds. The
#                                 receiver may have no backup cell, so this runs every time
#                                 rather than relying on saved settings.
#   ubx_common.py                 UBX framing and serial I/O shared by the two Python tools;
#                                 installed next to them, not a program itself.
#   configure-gps.service         Runs it; pulled in ahead of gpsd by the drop-in below.
#   10-configure-gps.conf         gpsd.service drop-in: Wants= + After=configure-gps.service.
#   gps_enable_high_performance.py
#                                 One-time, IRREVERSIBLE OTP write for 20 Hz on GPS + Galileo.
#                                 Installed as a manual tool only; nothing runs it.
#   gpsd                          /etc/default/gpsd: -n (feed chrony with no client) and -p
#                                 (passive: never reconfigure the receiver itself).
#   gps.conf                      /etc/chrony/conf.d/gps.conf: GPS message time and PPS as
#                                 chrony sources.
#   90-gps-internal.rules         udev: /dev/gps-internal, the name everything here uses for the
#                                 receiver's serial port.
#   90-pps-gps.rules              udev: /dev/pps-gps, a stable name for the timepulse's PPS
#                                 device (needs "dtoverlay=pps-gpio,gpiopin=26" in config.txt).
#
# gpsd.service is enabled at boot (not just gpsd.socket) so that, with -n, it reads the
# receiver and feeds chrony even when no client is connected.

install -m 755 files/configure_gps.py "${ROOTFS_DIR}/usr/local/sbin/"
install -m 644 files/ubx_common.py "${ROOTFS_DIR}/usr/local/sbin/"
# Replaced by configure_gps.py; only matters when re-applied to a live system (apply-on-pi.sh).
rm -f "${ROOTFS_DIR}/usr/local/sbin/configure_gps.sh"
install -m 755 files/gps_enable_high_performance.py "${ROOTFS_DIR}/usr/local/sbin/"

install -m 644 files/configure-gps.service "${ROOTFS_DIR}/etc/systemd/system/"
install -m 755 -d "${ROOTFS_DIR}/etc/systemd/system/gpsd.service.d"
install -m 644 files/10-configure-gps.conf "${ROOTFS_DIR}/etc/systemd/system/gpsd.service.d/"

install -m 644 files/gpsd "${ROOTFS_DIR}/etc/default/gpsd"

install -m 755 -d "${ROOTFS_DIR}/etc/chrony/conf.d"
install -m 644 files/gps.conf "${ROOTFS_DIR}/etc/chrony/conf.d/"

install -m 644 files/90-gps-internal.rules "${ROOTFS_DIR}/etc/udev/rules.d/"
install -m 644 files/90-pps-gps.rules "${ROOTFS_DIR}/etc/udev/rules.d/"

on_chroot << EOF
    systemctl enable gpsd.service
EOF
