#!/bin/bash

set -euo pipefail

if [[ $(/usr/bin/id -u) -ne 0 ]]; then
    echo "must be run as root"
    exit
fi

# BOOT0 -> high
pinctrl set 27 op dh

# Reset the chip with a short delay so it sticks
pinctrl set 17 op dh
sleep 0.01
pinctrl set 17 ip

sleep 0.2

# Release BOOT0 so it'll reboot normally later
pinctrl set 27 op dl

# Poke the STM32
stm32flash /dev/ttyAMA2
