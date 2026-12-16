# Dash platform

This repo builds the OS image for the dash: a Raspberry Pi CM5 with a screen, in a car. It's a
pi-gen fork; `README.md` is pi-gen's own documentation.

The split with the dash software (`cm5-dash-app`) is: **everything that's part of the hardware
platform lives here**, and the app repo only builds the dash and installs its own service
(`./install.sh` there). GPS, time sync and CAN are platform, because they're the box's
peripherals, whatever software uses them.

## Two images

Each build exports two images from stacked stages:

- **`-dash`** (`stage2-dash-hw`): the runtime image for the car. Everything the dash needs to
  run, including the shared libraries it links against, and no compiler or `-dev` packages.
- **`-dash-dev`** (`stage3-dash-dev`): the same plus the toolchain (`build-essential`, `cmake`,
  `git`, `gdb`), the `-dev` packages for building the dash on the Pi, `rpi-eeprom` for
  bootloader updates, and a few stock conveniences. For the bench.

A library the dash starts linking against needs its runtime package in `stage2-dash-hw/00-deps`
and its `-dev` package in `stage3-dash-dev/01-dev-tools`; anything only in the dev image is
missing on the car.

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
| `stage2-dash-hw/00-deps` | Packages (gpsd, chrony, can-utils, bluez, the dash's runtime libraries, ...), removing what the dash doesn't need (including systemd-timesyncd, replaced by chrony) |
| `stage2-dash-hw/01-disable-gbe` | Gigabit-Ethernet-disabling overlay |
| `stage2-dash-hw/02-serial-gadget-tty` | Console on the USB serial gadget |
| `stage2-dash-hw/03-start-can-device` | `can0` network config and hotplug rule, `slcan.service`, and `init_stm32.sh` (manual tool: check or flash the STM32 CAN bridge) |
| `stage2-dash-hw/04-gps` | Receiver configuration (`configure_gps.py` + unit + gpsd drop-in), gpsd options, chrony's GPS and PPS sources, the `/dev/pps-gps` udev rule, and the one-time high-performance tool |
| `stage2-dash-hw/05-display` | udev rule pointing `/dev/dri/by-path/platform-gpu-card` (the DRM device raylib opens first) at the DSI panel's controller instead of vc4 |
| `stage2-dash-hw/06-save-clock` | Timer saving the system time every 5 minutes, for systemd to start the next boot from when the RTC has no cell |
| `stage2-dash-hw/07-resize-root` | Grows the root partition and filesystem to fill the eMMC on first boot, without an initramfs |
| `stage2-dash-hw/99-clean-apt` | Drops apt's lists and caches so they don't inflate the image's root partition |
| `stage3-dash-dev/00-apt-update` | Fetches the package lists `99-clean-apt` dropped, for the dev tools' install |
| `stage3-dash-dev/01-dev-tools` | Toolchain and the dash's `-dev` packages |
| `stage3-dash-dev/99-clean-apt` | The same as `stage2-dash-hw`'s; both do nothing on a live Pi (`apply-on-pi.sh`) |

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

## Trimmed from stock pi-gen

The image is Pi 5 / CM5 only and has no use for much of what stock Raspberry Pi OS Lite ships,
so some of the stock stages are edited rather than undone later:

- **One kernel, no initramfs:** `stage0/02-firmware` installs only `linux-image-rpi-2712`,
  without the Pi 3/4 (`rpi-v8`) kernel or either set of headers. A placeholder package
  (`dash-no-initramfs`) provides `linux-initramfs-tool` for the kernel's dependency, so
  `initramfs-tools` is never installed and no initramfs is built; `config.txt` doesn't load one.
- **dpkg path excludes** (`stage0/00-dpkg-excludes`, in place before anything past debootstrap
  is installed): no docs (copyright files stay), man pages, info, translations, older Pis' boot
  blobs, the Pi 4's EEPROM images or the Pi 5's `latest` EEPROM channel. These apply on the
  device too.
- **Wi-Fi firmware:** only `firmware-brcm80211` (the CM5's own radio) in `stage2/02-net-tweaks`.
- **Stock extras dropped** from `stage2/01-sys-tweaks`: `mkvtoolnix`, `rpicam-apps-lite` (and
  the libcamera / TensorFlow Lite stack under it; there's no camera), `cifs-utils`, `ntfs-3g`,
  `udisks2`, the Pi 500 keyboard tools, `gdb`, `manpages-dev`, `rpi-connect-lite`, `man-db`
  (no man pages to show), `rpi-update` (pre-release kernels and firmware outside apt), and
  `apt-listchanges` (it reads changelogs from the excluded docs, and fetches each one instead).
  `raspi-utils` is narrowed to `raspi-utils-core` (`vcgencmd`, `pinctrl`, ...).
- **Moved to `stage3-dash-dev`:** `strace`, `file`, `p7zip-full`, `ssh-import-id`, `python3-venv`,
  `lua5.1`, `luajit`, and `rpi-eeprom`. The car's image doesn't update its own bootloader EEPROM:
  that's done on the bench, with the `-dash-dev` image or `apply-on-pi.sh stage3-dash-dev`.
- **Recommends purged** in `stage2-dash-hw/00-deps`: `mesa-vulkan-drivers`, `iso-codes`, `sq`,
  and `rpi-eeprom` and `ssh-import-id` (both recommended by `raspberrypi-sys-mods`). Taking
  `rpi-eeprom` out also takes full Perl and binutils with it.
- **No apt package lists** in the image (`export-image/02-set-sources`): run `apt update` before
  installing anything on the dash. That update fetches arm64 lists only: no armhf foreign
  architecture (stock adds it for 32-bit packages) and no description translations
  (`stage0/00-configure-apt`), a third of stock's ~150MB.
- **Tighter partitions:** the boot partition is 128MiB (`BOOT_SIZE_MB` in `config`, a setting
  added to `build.sh`; stock is 512MiB), and `stage2-dash-hw/99-clean-apt` drops apt's lists and
  caches before `export-image` measures the root filesystem, so they don't inflate the root
  partition. First boot grows root to fill the eMMC either way.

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
