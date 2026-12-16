#!/bin/bash -e

# Keep docs, man pages, translations and other Pis' firmware out of the image: see the
# file for the list. It's in place before anything but debootstrap's base system is
# installed, so dpkg skips those paths from here on; the base system's copies are
# deleted below.
install -m 755 -d "${ROOTFS_DIR}/etc/dpkg/dpkg.cfg.d"
install -m 644 files/90-dash-excludes "${ROOTFS_DIR}/etc/dpkg/dpkg.cfg.d/"

find "${ROOTFS_DIR}/usr/share/doc" -mindepth 1 \( -type f -o -type l \) ! -name copyright -delete
find "${ROOTFS_DIR}/usr/share/locale" -mindepth 1 \( -type f -o -type l \) ! -name locale.alias -delete
rm -rf "${ROOTFS_DIR}"/usr/share/{man,info,lintian}/*
# Leave the emptied directories: dpkg removes a package's directories itself when it goes.
