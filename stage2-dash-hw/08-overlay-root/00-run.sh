#!/bin/bash -e

# The read-only root, under an overlay, and /data. See files/dash-init for the boot side.
#
#   dash-init                   The kernel's init (cmdline.txt: "ro init=/usr/local/sbin/dash-init
#                               dash.data=PARTLABEL=..."). Mounts / as an overlay with a tmpfs
#                               upper layer, mounts the data partition on /data and bind-mounts
#                               the paths in dash-persist from it, then execs systemd.
#   dash-persist                /etc/dash-persist: what survives a reboot.
#   dash-dev                    Dev mode on/off (dash.dev=1 in cmdline.txt: the upper layer on
#                               /data, keyed by /etc/dash-build-id from export-image), and
#                               listing and pruning the dev layers.
#   10-dash-host-keys.conf      sshd_config.d drop-in: host keys from /var/lib/ssh-host-keys,
#   dash-ssh-host-keys.service  generated there once. (Stock generates them into /etc/ssh on
#                               systemd's first boot, which never happens here: dash-init gives
#                               systemd a machine ID from the start.)
#   50-dash.conf                journald.conf.d drop-in: a persistent journal, capped.
#   e2fsck.conf                 Don't trust the clock when checking /data at boot.
#
# systemd-machine-id-commit.service is masked: it exists to write a machine ID generated on
# first boot into a read-only /etc, runs whenever /etc/machine-id is a mount point, and fails
# on dash-init's bind mount (not a tmpfs) at every boot. dash-init writes the ID itself.
#
# The partitions themselves come from export-image/prerun.sh (BOOT_SIZE_MB, ROOT_SIZE_MB and
# DATA_SIZE_MB in config); stage1's cmdline.txt and fstab carry the rest.

install -m 755 files/dash-init "${ROOTFS_DIR}/usr/local/sbin/"
# In bin, not sbin: "dash-dev" alone (the status) is for any user, and only root gets sbin in PATH
install -m 755 files/dash-dev "${ROOTFS_DIR}/usr/local/bin/"
install -m 644 files/dash-persist "${ROOTFS_DIR}/etc/"

# Mount points dash-init uses, in the read-only root
install -m 755 -d "${ROOTFS_DIR}/data"
install -m 755 -d "${ROOTFS_DIR}"/overlay/{ro,rw,new,old}

install -m 644 files/10-dash-host-keys.conf "${ROOTFS_DIR}/etc/ssh/sshd_config.d/"
install -m 644 files/dash-ssh-host-keys.service "${ROOTFS_DIR}/etc/systemd/system/"
install -m 755 -d "${ROOTFS_DIR}/var/lib/ssh-host-keys"

install -m 755 -d "${ROOTFS_DIR}/etc/systemd/journald.conf.d"
install -m 644 files/50-dash.conf "${ROOTFS_DIR}/etc/systemd/journald.conf.d/"

install -m 644 files/e2fsck.conf "${ROOTFS_DIR}/etc/"

on_chroot << EOF
    systemctl enable dash-ssh-host-keys.service
    systemctl mask systemd-machine-id-commit.service
EOF
