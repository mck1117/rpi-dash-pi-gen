#!/bin/bash -e

# The Wi-Fi access point: an SSID of raydash- and 4 random characters, and a random password, made
# once per box and shown on the dash's status page, so anyone in the car can join it without a
# shell or a cable.
#
#   dash-wifi-ap           Run at every boot, before NetworkManager. Creates /data/wifi-ap.conf
#                          (ssid=, psk= and country= lines) the first time, sets the regulatory
#                          domain from country=, writes NetworkManager's connections for it and
#                          turns NetworkManager's Wi-Fi switch on.
#   dash-wifi-ap.service   Runs it.
#
# /data/wifi-ap.conf is the source of truth: the connections are rewritten from it every boot, so
# editing it (or deleting it, for a new name and password) and rebooting is all it takes. It's
# world readable on purpose: raydash, running as pi, shows it on the screen anyway. Without /data
# (dash-init's fallback) it lands on the tmpfs and a new password is made each boot; the screen
# still shows the right one.
#
# Bands: with a country (US by default), 5 GHz channel 36 first, which needs no radar detection
# (DFS) almost anywhere, and 2.4 GHz channel 6 if that fails to start. Without one, the radio is
# in the world domain, where 5 GHz is receive-only, so 2.4 GHz channel 6 only. DFS channels
# (52-144) are never used: the Pi's firmware can't do radar detection as an access point.
#
# Either way it's NetworkManager's "shared" mode: 10.42.0.1/24 on wlan0, with DHCP and DNS from
# dnsmasq. That takes wlan0: the CM5's radio doesn't reliably do an access point and a client
# connection at once.
#
# config.txt (stage1) no longer has dtoverlay=disable-wifi. The stock image keeps NetworkManager's
# Wi-Fi switch off until a country is set (stage2/02-net-tweaks); dash-wifi-ap turns it on.

install -m 755 files/dash-wifi-ap "${ROOTFS_DIR}/usr/local/sbin/"
install -m 644 files/dash-wifi-ap.service "${ROOTFS_DIR}/etc/systemd/system/"

on_chroot << EOF
    systemctl enable dash-wifi-ap.service
EOF
