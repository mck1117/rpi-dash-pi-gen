#!/bin/bash -e

# The DSI panel: make it the DRM device raylib opens first (see the rule for why).
install -m 644 files/90-dsi-display.rules "${ROOTFS_DIR}/etc/udev/rules.d/"
