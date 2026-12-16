#!/bin/bash -e

# No initramfs: the dash boots straight from the kernel (config.txt leaves auto_initramfs off), so
# generating one only costs build time and ~30MB of images nothing loads.
#
# The kernel packages depend on "initramfs-tools | linux-initramfs-tool". This empty package
# provides linux-initramfs-tool; installed before the kernel, it satisfies that dependency, so
# apt never pulls in initramfs-tools. Postinsts that call update-initramfs check for it first,
# and the update-initramfs triggers they fire go to nobody.
PKG_DIR="${ROOTFS_DIR}/tmp/dash-no-initramfs"
rm -rf "${PKG_DIR}"
install -m 755 -d "${PKG_DIR}/DEBIAN"
cat > "${PKG_DIR}/DEBIAN/control" <<- CONTROL
	Package: dash-no-initramfs
	Version: 1
	Architecture: all
	Maintainer: cm5-dash-os <root@localhost>
	Priority: optional
	Section: kernel
	Provides: linux-initramfs-tool
	Description: Stands in for an initramfs generator on the dash
	 The dash boots without an initramfs. This provides linux-initramfs-tool so the
	 kernel packages install without initramfs-tools.
CONTROL

on_chroot << CHROOT
	dpkg-deb --build /tmp/dash-no-initramfs /tmp/dash-no-initramfs.deb
	dpkg -i /tmp/dash-no-initramfs.deb
CHROOT
rm -rf "${PKG_DIR}" "${ROOTFS_DIR}/tmp/dash-no-initramfs.deb"
