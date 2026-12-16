#!/bin/bash -e

# Keep the system clock roughly right, and moving forward, across power cuts without an RTC cell.
#
# With no cell the RTC comes up at 1970 every boot. systemd then advances the clock to the mtime
# of /var/lib/systemd/timesync/clock ("System time advanced to timestamp on ..." in the journal;
# see "System clock epoch" in systemd(1)). Normally systemd-timesyncd keeps that file current,
# but chrony replaces timesyncd here, so nothing touched it and every boot started at the same
# frozen time -- the dash then gave every unsynced session's log the same name.
#
#   save-clock.service / .timer   Touch the file every 5 minutes. After a power cut the next boot
#                                 starts at most ~5 minutes behind when the power went (plus the
#                                 time the car was off, which nothing can know). chrony's step
#                                 once NTP/GPS arrives still does the real correction.
#
# Touching only updates the inode's timestamp, with no file content to tear, so yanking power
# mid-save can't corrupt it (unlike fake-hwclock's data file). No save at clean shutdown: the
# car never shuts down cleanly, and 5 minutes is the resolution anyway.

install -m 644 files/save-clock.service "${ROOTFS_DIR}/etc/systemd/system/"
install -m 644 files/save-clock.timer "${ROOTFS_DIR}/etc/systemd/system/"

# Purging timesyncd may take its state directory with it. Creating the file at image build also
# gives a fresh image's first boot the build time as its floor.
install -m 755 -d "${ROOTFS_DIR}/var/lib/systemd/timesync"
touch "${ROOTFS_DIR}/var/lib/systemd/timesync/clock"

on_chroot << EOF
    systemctl enable save-clock.timer
EOF
