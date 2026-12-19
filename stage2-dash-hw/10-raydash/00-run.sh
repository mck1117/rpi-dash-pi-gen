#!/bin/bash -e

# The dash itself: cm5-dash-app's raydash .deb, staged by hand in files/ (gitignored). Its CI job
# package-deb builds it (natively, on arm64), as does its deploy.sh --package-only. Exactly one
# raydash_*_arm64.deb is expected there; with none, the image is built without the dash, with a
# warning.
#
# The package installs /usr/bin/raydash, its resources and web interface, and dash.service and
# raydash-web.service, which its postinst enables (in a chroot, without starting them). apt rather
# than dpkg -i, so a runtime dependency missing from 00-deps is pulled in rather than leaving the
# package half-configured. Before 99-clean-apt, which drops the package lists apt needs here.
# stage3-dash-dev copies this rootfs, so the -dash-dev image gets the same package.
#
# On a live Pi (apply-on-pi.sh) this installs the staged package the same way.

shopt -s nullglob
debs=(files/raydash_*_arm64.deb)
if [ ${#debs[@]} -eq 0 ]; then
	echo "WARNING: no raydash_*_arm64.deb in $(pwd)/files: building WITHOUT the dash" >&2
	exit 0
fi
if [ ${#debs[@]} -gt 1 ]; then
	echo "ERROR: more than one raydash .deb in $(pwd)/files: ${debs[*]}" >&2
	exit 1
fi
echo "Installing $(basename "${debs[0]}")"

install -m 644 "${debs[0]}" "${ROOTFS_DIR}/tmp/raydash.deb"
on_chroot << 'EOF'
	# No package lists on a live Pi (the image is built without them)
	ls /var/lib/apt/lists/*_Packages > /dev/null 2>&1 || apt-get update
	apt-get install -y /tmp/raydash.deb
	rm /tmp/raydash.deb
	dpkg-query -W raydash
EOF
