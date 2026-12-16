# Dash platform

This repo builds the OS image for the dash: a Raspberry Pi CM5 with a screen, in a car. It's a
pi-gen fork; `README.md` is pi-gen's own documentation.

The split with the dash software (`cm5-dash-app`) is: **everything that's part of the hardware
platform lives here**, and the app repo only builds the dash and installs its own service
(`./install.sh` there). GPS, time sync and CAN are platform, because they're the box's
peripherals, whatever software uses them.

## What the platform provides

This is the contract the dash software relies on:

- **gpsd** on `localhost:2947`, serving the u-blox MAX-M10S on `/dev/ttyAMA4`, configured for
  UBX output at its rated navigation rate before every gpsd start. Fixes include GPS time.
- **System time** synced by chrony: NTP when the modem has a connection, GPS message time from
  gpsd without one (PPS once enabled), and the battery-backed RTC from boot when a cell is fitted.
  Without a cell, boot starts from the last time saved (every 5 minutes), so until chrony syncs
  the clock is behind by about how long the car was off, but never goes backwards between boots.
- **CAN interfaces** up: `can0` (MCP2515 on SPI) via systemd-networkd, and `slcan0` (the STM32
  bridge on `/dev/ttyAMA2`) via `slcan.service`.
- **The DSI display** through DRM/KMS, as `/dev/dri/by-path/platform-gpu-card`.
- **The `pi` user.**

## Where things are

| Step | What it does |
|---|---|
| `stage1/00-boot-files/files/config.txt` | Boot config: CAN, UARTs, display, USB host mode, PPS, RTC charging (commented) |
| `stage2-dash-hw/00-deps` | Packages (gpsd, chrony, can-utils, bluez, ...), removing what the dash doesn't need (including systemd-timesyncd, replaced by chrony) |
| `stage2-dash-hw/01-disable-gbe` | Gigabit-Ethernet-disabling overlay |
| `stage2-dash-hw/02-serial-gadget-tty` | Console on the USB serial gadget |
| `stage2-dash-hw/03-start-can-device` | `can0` network config and hotplug rule, `slcan.service`, and `init_stm32.sh` (manual tool: check or flash the STM32 CAN bridge) |
| `stage2-dash-hw/04-gps` | Receiver configuration (`configure_gps.py` + unit + gpsd drop-in), gpsd options, chrony's GPS and PPS sources, the `/dev/pps-gps` udev rule, and the one-time high-performance tool |
| `stage2-dash-hw/05-display` | udev rule pointing `/dev/dri/by-path/platform-gpu-card` (the DRM device raylib opens first) at the DSI panel's controller instead of vc4 |
| `stage2-dash-hw/06-save-clock` | Timer saving the system time every 5 minutes, for systemd to start the next boot from when the RTC has no cell |

Each file explains itself; the GPS step's `00-run.sh` has an overview of its files.

## Board notes

- **USB must be in host mode** (`dtoverlay=dwc2,dr_mode=host` in `config.txt`). D+/D- are swapped
  on the board, so the USB-C port is the only working one, and it has to be host. That makes
  `02-serial-gadget-tty` (a login console over the USB serial gadget, which needs peripheral
  mode) inert on this board; it's kept for hardware where peripheral mode works.
- **Bluetooth is kept** (`disable-bt` commented out, `bluez` installed) for BLE TPMS sensors.
- **`config.txt` is the whole boot config,** copied from the car and commented where a setting
  is non-obvious (PCIe slot off for boot time, `nohdmi` vs the legacy `hdmi_*` lines, PPS, the
  RTC cell's charging line). Steps don't append to it.

## Changing a platform piece without reflashing

Building the image is heavy. To try a change on a running dash, clone this repo on the Pi and
re-apply just the step you changed:

```bash
sudo ./apply-on-pi.sh stage2-dash-hw/04-gps
sudo systemctl restart gpsd        # re-runs configure-gps first
```

It runs the same step scripts the image build does, with the live system as the target (see the
script's header). Only the dash's own stages can be applied this way; the stock pi-gen stages
would overwrite boot files such as `cmdline.txt`. The image stays the source of truth: commit
the change here, and the next image has it.

## Background

`docs/gps_findings.md` and `docs/channel_sample_times.md` in `cm5-dash-app` explain the GPS and
time setup: why the receiver is configured this way, the backup cell, and how chrony's sources
fit together.
