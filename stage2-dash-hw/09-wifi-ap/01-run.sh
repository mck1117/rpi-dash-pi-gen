#!/bin/bash -e

# The Wi-Fi access point: an SSID of raydash- and 4 random characters, and a random password, made
# once per box and shown on the
# dash's status page, so anyone in the car can join it without a shell or a cable.
#
#   dash-wifi-ap           Run at every boot, before NetworkManager. Creates /data/wifi-ap.conf
#                          (ssid= and psk= lines) the first time, then writes NetworkManager's
#                          connection for it and turns NetworkManager's Wi-Fi switch on.
#   dash-wifi-ap.service   Runs it.
#
# /data/wifi-ap.conf is the source of truth: the connection is rewritten from it every boot, so
# editing it (or deleting it, for a new name and password) and rebooting is all it takes. It's world
# readable on purpose: raydash, running as pi, shows it on the screen anyway. Without /data
# (dash-init's fallback) it lands on the tmpfs and a new password is made each boot; the screen
# still shows the right one.
#
# The access point is NetworkManager's "shared" mode: 10.42.0.1/24 on wlan0, with DHCP and DNS
# from dnsmasq. That takes wlan0: the CM5's radio doesn't reliably do an access point and a
# client connection at once.
#
# config.txt (stage1) no longer has dtoverlay=disable-wifi. The stock image keeps NetworkManager's
# Wi-Fi switch off until the regulatory domain is set (stage2/02-net-tweaks); dash-wifi-ap turns it
# on. Set WPA_COUNTRY in config to put the radio in the right domain; without it the radio uses
# the world domain, where channel 6 (the one used here) is allowed everywhere.

install -m 755 files/dash-wifi-ap "${ROOTFS_DIR}/usr/local/sbin/"
install -m 644 files/dash-wifi-ap.service "${ROOTFS_DIR}/etc/systemd/system/"

on_chroot << EOF
    systemctl enable dash-wifi-ap.service
EOF
