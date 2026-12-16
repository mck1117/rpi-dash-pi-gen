#!/bin/bash
#
# Put the STM32 CAN bridge (slcan0, on /dev/ttyAMA2) into its ROM bootloader, and optionally
# flash it.
#
# Usage (as root):
#   init_stm32.sh                 # just check the bootloader answers
#   init_stm32.sh firmware.hex    # flash, verify, and start the new firmware
#
# GPIO 27 drives the STM32's BOOT0 (pulled down on the board), GPIO 17 its reset. slcand holds
# /dev/ttyAMA2 while slcan.service runs, so that's stopped for the duration. On the way out --
# success or failure -- the STM32 is reset with BOOT0 released, so it boots its firmware rather
# than staying in the bootloader, and slcan.service is started again if it was running.

set -euo pipefail

if [[ $(/usr/bin/id -u) -ne 0 ]]; then
    echo "must be run as root"
    exit 1
fi

hex_file=""
if [[ $# -gt 0 ]]; then
    hex_file="$1"
    if [[ ! -f "$hex_file" ]]; then
        echo "no such file: $hex_file"
        exit 1
    fi
fi

slcan_was_active=0
if systemctl is-active --quiet slcan.service; then
    slcan_was_active=1
fi

back_to_firmware() {
    # BOOT0 released (the board pulls it down), then reset: the STM32 boots its firmware
    pinctrl set 27 ip
    pinctrl set 17 op dh
    sleep 0.5
    pinctrl set 17 ip
    sleep 0.5

    if [[ $slcan_was_active == 1 ]]; then
        systemctl start slcan.service || echo "warning: slcan.service didn't start" >&2
    fi
}
trap back_to_firmware EXIT

if [[ $slcan_was_active == 1 ]]; then
    systemctl stop slcan.service
fi

# BOOT0 -> high
pinctrl set 27 op dh

# Reset the chip with a short delay so it sticks
pinctrl set 17 op dh
sleep 0.5
pinctrl set 17 ip

sleep 0.5

# Release BOOT0 so it'll reboot normally later (the board pulls it down)
pinctrl set 27 ip

if [[ -n "$hex_file" ]]; then
    # Flash the given hex file
    stm32flash -w "$hex_file" -v -g 0x0 /dev/ttyAMA2
else
    # Poke the STM32
    stm32flash /dev/ttyAMA2
fi
