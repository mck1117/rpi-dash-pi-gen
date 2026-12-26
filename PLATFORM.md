# Dash platform

This repo builds the OS image for the dash: a Raspberry Pi CM5 with a screen, in a car. It's a
pi-gen fork; `README.md` is pi-gen's own documentation.

The split with the dash software (`cm5-dash-app`) is: **everything that's part of the hardware
platform lives here**, and the app repo only builds the dash and installs its own service
(`./install.sh` there). GPS, time sync and CAN are platform, because they're the box's
peripherals, whatever software uses them.

The image can also ship the dash: put a `raydash_*_arm64.deb` (from the app's CI job
`package-deb`, or its `deploy.sh --package-only`) in `stage2-dash-hw/10-raydash/files/` before
building, and both images have it installed, with `dash.service` enabled. Without one, the build
warns and the images have no dash.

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

- **gpsd** on `localhost:2947`, serving the u-blox MAX-M10S, configured for UBX output at its rated
  navigation rate before every gpsd start. Fixes include GPS time. The receiver is
  `/dev/gps-internal` (a udev name for its UART), and it's the first device in
  `/etc/default/gpsd`: the dash uses gpsd's first device unless its config names another, so any
  receiver added goes after it.
- **System time** synced by chrony: NTP when the modem has a connection, GPS message time from
  gpsd without one (PPS once enabled), and the battery-backed RTC from boot when a cell is fitted.
  Without a cell, boot starts from the last time saved (every 5 minutes), so until chrony syncs
  the clock is behind by about how long the car was off, but never goes backwards between boots.
- **CAN interfaces** up: `can0` (MCP2515 on SPI) via systemd-networkd, and `slcan0` (the STM32
  bridge on `/dev/ttyAMA2`) via `slcan.service`.
- **The DSI display** through DRM/KMS, as `/dev/dri/by-path/platform-gpu-card`: the Raspberry Pi
  Touch Display 2, 5" or 7" (same 720x1280, different overlays). `dash-display.service` works out
  which is fitted and loads its overlay after boot, before `dash.service` (which names it: ordered
  after it, but only `Wants` it, so with no panel the dash still starts). A panel it can't identify gets
  the 7"; `/data/display` containing `5inch` or `7inch` overrides it.
- **A Wi-Fi access point** on `wlan0` (NetworkManager, `10.42.0.1/24`, DHCP for clients): SSID
  `raydash-` plus 4 random letters/digits (so neighbouring cars don't collide) and a random
  8-letter password, made on first boot, both in `/data/wifi-ap.conf`
  (`ssid=`, `psk=` and `country=` lines, world readable), which the dash shows on its status
  page. 5 GHz channel 36 when a country is set (US by default), else 2.4 GHz channel 6.
- **The `pi` user.**
- **Storage:** `/` resets to the image at every boot; `/data` and what's under `/home` persist
  (see below). Write anything meant to last under `/data` or in `/home/pi`.

## Storage: read-only root, overlay, /data

| Partition | Filesystem | Size (`config`) | Mounted |
|---|---|---|---|
| 1 `dash-autoboot` | FAT16 | 32MiB | not mounted; `autoboot.txt` says which slot boots |
| 2 `dash-boot-a`, 3 `dash-boot-b` | FAT16 | 128MiB each (`BOOT_SIZE_MB`) | the running slot's on `/boot/firmware`, read-write |
| 4 `dash-root-a`, 5 `dash-root-b` | ext4, no journal | 2GiB each, fixed (`ROOT_SIZE_MB`) | the running slot's, read-only, as the overlay's lower layer |
| 6 `dash-data` | ext4 | 256MiB in the image (`DATA_SIZE_MB`), grown to fill the eMMC on first boot | `/data`, read-write, shared by both slots |

The table is GPT, and everything finds partitions by name (`PARTLABEL=`). Slot B is empty until the
first update.

The kernel runs `dash-init` (`init=` in `cmdline.txt`) instead of systemd. It mounts `/` as an
overlay of the read-only root partition with a tmpfs on top, mounts the data partition
(`dash.data=` in `cmdline.txt`) on `/data`, bind-mounts the paths listed in `/etc/dash-persist`
from `/data/state/<same path>`, then starts systemd. So:

- **Everything written to `/` is in RAM and gone at reboot,** except the persisted paths (and
  except in dev mode, below). A power cut can't damage the root partition: nothing ever writes
  to it.
- **Persisted** (`/etc/dash-persist`): the machine ID, the saved clock, chrony's drift, Bluetooth
  pairings, NetworkManager's connections and state, SSH host keys, the journal (capped at 64MB),
  and `/home` (the dash checkout, its config and logs). Each is copied from the image the first
  time it's needed.
- **`/overlay/ro`** is the root partition as built; **`/overlay/rw/upper`** is what has changed
  since boot.
- **If something's wrong** with the data partition, `dash-init` still brings up the overlay and
  nothing persists; if the overlay itself fails, systemd starts on the bare read-only root.
  Either way it says why in the kernel log (`journalctl -k | grep dash-init`). To boot without
  `dash-init` at all, remove `ro init=... dash.data=...` from `cmdline.txt` on the boot partition.

### Dev mode

For working on a Pi without reflashing: `sudo dash-dev on`, then reboot. The overlay's upper
layer is then `/data/overlay/<build id>/` instead of a tmpfs, so everything written to `/`
persists: `apt install`, `apply-on-pi.sh`, edited config. `sudo dash-dev off` (and a reboot)
goes back to the image as built; the layer stays on `/data` for next time.

- `dash-dev` alone shows the mode now and from the next boot, this image's build id, and the
  dev layers with their sizes. `sudo dash-dev prune` deletes the layers not in use.
- **The build id** (`/etc/dash-build-id`, written by `export-image/04-dash-build-id`) is unique
  per build and per image (`-dash` and `-dash-dev` differ). After flashing or updating, dev mode
  starts from an empty layer: files from a layer made over another image would shadow the new
  image's. Reinstall what you need, or keep it in the image.
- **The boot partition isn't layered.** A kernel or firmware package installed in dev mode
  writes `/boot/firmware` for real, while the kernel's modules land in the dev layer; with dev
  mode off again the kernel boots without its modules. Reflash instead.
- `dash-init` logs the dev layer it uses (`journalctl -k | grep dash-init`); without `/data`,
  dev mode falls back to the tmpfs.

## Updates

The whole system, OS and dash together, is updated from the dash's web page, without flashing. Each
image build also makes `deploy/<image name>.update`: upload it under "System update", then press
"Restart to finish". (A dash from before the two-slot layout has to be flashed once first, which
wipes `/data`.)

- **The upload is written straight to the slot that isn't running,** then read back and checked.
  The running system isn't touched, and an upload cut short just has to be done again.
- **The restart is a trial.** The bootloader's tryboot starts the new slot for one boot only. If
  the dash, its web page and NetworkManager all stay up for 60 seconds, the new slot is kept.
  If they don't within 3 minutes, the dash restarts into the old version. A hang or a kernel panic
  resets it (hardware watchdog, `panic=10`), also into the old version, and so does cutting the
  power before the minute is up. The page says what happened, and can try again.
- **`/data` is shared,** so configs, logs, tracks and the Wi-Fi password carry over. Paths in
  `/etc/dash-persist` keep their copy on `/data`: a newer image's version of those isn't picked up.
- **The boot partition is replaced,** so hand edits to `config.txt` or `cmdline.txt` are lost, and
  dev mode is off after an update.
- **Older versions install the same way,** and so does `-dash-dev` over `-dash` or the other way round.
- **Updates aren't signed.** Checksums catch damage, but anyone on the dash's network can install one.
- **A dash that can't stay up can't be updated:** on a bench unit where `dash.service` keeps
  failing (no screen, say), every update goes back.

Over ssh: `sudo dash-update status`, and `sudo dash-update install - < file`, then
`sudo dash-update restart`. The log is `journalctl -u 'dash-update*'`.

The web server (`cm5-dash-app`) isn't root, so it passes the upload to `dash-update` through
`/run/dash-update.sock`, and reads the outcome from `/data/update/state.json`. Those two, the file
format and the scheme are described in `stage2-dash-hw/11-update/files/dash-update`. Its tests need
neither root nor a Pi: `python3 stage2-dash-hw/11-update/test/test_dash_update.py`.

**Not tried on a dash yet.** On the first one, check that it boots from GPT, that `/data` grows
(`df -h /data`), then one good update and one that loses power during the trial minute.

## Where things are

| Step | What it does |
|---|---|
| `stage1/00-boot-files/files/config.txt` | Boot config: CAN, UARTs, display, USB host mode, PPS, RTC charging (commented) |
| `stage2-dash-hw/00-deps` | Packages (gpsd, chrony, can-utils, bluez, the dash's runtime libraries, ...), removing what the dash doesn't need (including systemd-timesyncd, replaced by chrony) |
| `stage2-dash-hw/01-disable-gbe` | Gigabit-Ethernet-disabling overlay |
| `stage2-dash-hw/02-serial-gadget-tty` | Console on the USB serial gadget |
| `stage2-dash-hw/03-start-can-device` | `can0` network config and hotplug rule, `slcan.service`, and `init_stm32.sh` (manual tool: check or flash the STM32 CAN bridge) |
| `stage2-dash-hw/04-gps` | Receiver configuration (`configure_gps.py` + unit + gpsd drop-in), gpsd options, chrony's GPS and PPS sources, the `/dev/gps-internal` and `/dev/pps-gps` udev rules, and the one-time high-performance tool |
| `stage2-dash-hw/05-display` | udev rule pointing `/dev/dri/by-path/platform-gpu-card` (the DRM device raylib opens first) at the DSI panel's controller instead of vc4; `dash-display-init` + `dash-display.service`, which identify the panel and load its overlay at runtime (config.txt has none) |
| `stage2-dash-hw/06-save-clock` | Timer saving the system time every 5 minutes, for systemd to start the next boot from when the RTC has no cell |
| `stage2-dash-hw/07-resize-data` | Grows the data partition and filesystem to fill the eMMC on first boot |
| `stage2-dash-hw/08-overlay-root` | `dash-init`, `/etc/dash-persist`, `dash-dev`, and what moves to `/data` with them: SSH host keys, the persistent journal |
| `stage2-dash-hw/09-wifi-ap` | The Wi-Fi access point: `dash-wifi-ap` makes `/data/wifi-ap.conf` once; every boot, sets the regulatory domain from it, writes NetworkManager's connections (5 GHz, 2.4 GHz fallback) and turns NetworkManager's Wi-Fi on |
| `stage2-dash-hw/10-raydash` | Installs the dash's `.deb` from `files/` (staged by hand, gitignored), if there is one |
| `stage2-dash-hw/11-update` | `dash-update`, its socket for the web server, and the unit that confirms or undoes an update after the restart |
| `export-image/06-dash-update` | Makes the `.update` file from the finished image |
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
- **Wi-Fi is the access point** (`disable-wifi` commented out). To change its password, edit
  `/data/wifi-ap.conf` and reboot; delete it and reboot for a new random name and password.
- **Wi-Fi country:** `country=` in `/data/wifi-ap.conf`, `US` by default, sets the regulatory
  domain at boot. With one, the access point is on 5 GHz channel 36 (no radar detection needed
  almost anywhere), and NetworkManager falls back to 2.4 GHz channel 6 if that won't start; blank
  or not a two-letter code, 2.4 GHz channel 6 only. Set it to where the car is racing: the radio
  may only use that country's channels. Radar-detection (DFS) channels are never used, since the
  Pi's firmware can't do it as an access point.
- **Kernel boot is trimmed to ~0.75 s** (from ~1.55 s), found with `initcall_debug` and sorting
  the initcalls by duration. Two changes: `dtparam=pciex1=off` in `config.txt` (the empty
  external PCIe slot was probed for ~345 ms), and `initcall_blacklist=init_kprobe_trace,init_blk_tracer`
  in `cmdline.txt`. The second is a one-time ~470 ms wait in the first tracing initcall to run;
  blacklisting one just moves it to the next, so both are listed. The cost is kprobe events and
  `blktrace`, which nothing here uses. If a kernel update adds another tracing initcall that
  takes the wait, boot gets ~470 ms slower again: re-run with `initcall_debug log_buf_len=8M`
  appended to the command line and sort `dmesg` by "returned ... after N usecs".
- **`config.txt` is the whole boot config,** copied from the car and commented where a setting
  is non-obvious (PCIe slot off, `nohdmi` vs the legacy `hdmi_*` lines, PPS, the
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
- **Partitions:** boot, root and data sizes are settings (`BOOT_SIZE_MB`, `ROOT_SIZE_MB`,
  `DATA_SIZE_MB` in `config`, added to `build.sh`; stock has a 512MiB boot partition and a root
  sized to its contents, grown on first boot). The root partition's unused space is never written
  in the image file, so it costs nothing in the download or a bmap flash.

## Changing a platform piece without reflashing

Building the image is heavy. To try a change on a running dash, clone this repo on the Pi and
re-apply just the step you changed:

```bash
sudo ./apply-on-pi.sh stage2-dash-hw/04-gps
sudo systemctl restart gpsd        # re-runs configure-gps first
```

It runs the same step scripts the image build does, with the live system as the target (see the
script's header). With the read-only root, what it changes lands in the overlay's tmpfs and lasts
until the next reboot (unless it's under a persisted path), which suits trying things out; in
dev mode it persists. Only the dash's own stages can be applied this way; the stock pi-gen
stages would overwrite boot files such as `cmdline.txt`. The image stays the source of truth: commit
the change here, and the next image has it.

## Background

`docs/gps_findings.md` and `docs/channel_sample_times.md` in `cm5-dash-app` explain the GPS and
time setup: why the receiver is configured this way, the backup cell, and how chrony's sources
fit together.
