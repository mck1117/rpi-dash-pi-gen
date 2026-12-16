#!/bin/bash -e

dtc -@ -Hepapr -I dts -O dtb -o "${ROOTFS_DIR}/boot/overlays/disable-gigabit-ethernet.dtbo" files/disable-gigabit-ethernet.dts

# The dtoverlay=disable-gigabit-ethernet line itself is in config.txt (stage1/00-boot-files),
# which is the whole boot config; appending it here as well would load the overlay twice.
