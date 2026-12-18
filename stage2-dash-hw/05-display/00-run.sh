#!/bin/bash -e

# The DSI panel: make it the DRM device raylib opens first (see the rule for why).
install -m 644 files/90-dsi-display.rules "${ROOTFS_DIR}/etc/udev/rules.d/"

# Which panel is fitted (Touch Display 2, 5" or 7"): config.txt loads no panel overlay. This
# works out which is fitted at every boot and loads its overlay; see dash-display-init.
install -m 755 files/dash-display-init "${ROOTFS_DIR}/usr/local/sbin/"
install -m 644 files/dash-display.service "${ROOTFS_DIR}/etc/systemd/system/"

# (dash.service, from the raydash package, orders itself after dash-display.service.)

on_chroot << EOF
    systemctl enable dash-display.service
EOF
