#!/bin/bash
#
# Apply image-build steps to the Raspberry Pi this runs on, without building or flashing an image.
#
# For iterating on platform pieces (GPS configuration, gpsd/chrony settings, CAN units, ...) on
# a running dash: clone this repo on the Pi, edit, and re-apply just the step you changed. The
# image build stays the source of truth -- this runs the very same step scripts, with the live
# system as the target instead of the image's root filesystem.
#
# On an image with the read-only root (stage2-dash-hw/08-overlay-root), / is an overlay with a
# tmpfs on top: what this changes lasts until the next reboot, unless it's under a path in
# /etc/dash-persist or the Pi is in dev mode ("sudo dash-dev on", then reboot). To keep a change
# for good, commit it and reflash.
#
# Usage (on the Pi):
#   sudo ./apply-on-pi.sh stage2-dash-hw/04-gps [stage2-dash-hw/03-start-can-device ...]
#   sudo ./apply-on-pi.sh stage2-dash-hw          # every step of a stage, in order
#
# Follows pi-gen's per-step conventions (see build.sh), for each NN prefix in order:
#   NN-debconf        debconf-set-selections
#   NN-packages-nr    apt-get install --no-install-recommends
#   NN-packages       apt-get install
#   NN-patches        SKIPPED (quilt patches against the image rootfs; not safe on a live system)
#   NN-run.sh         run with ROOTFS_DIR="" (so "${ROOTFS_DIR}/etc/..." is /etc/...), and
#                     on_chroot running its heredoc directly with bash
#   NN-run-chroot.sh  run directly with bash
#
# Only the dash's own stages are allowed (stage2-dash-hw, stage3-dash-dev). The stock pi-gen
# stages bootstrap the system and overwrite boot files such as cmdline.txt, which on a live Pi
# can leave it unbootable.

set -euo pipefail

ALLOWED_STAGES=(stage2-dash-hw stage3-dash-dev)

die() { echo "ERROR: $*" >&2; exit 1; }

[[ $# -gt 0 ]] || die "usage: sudo $0 <stage>/<NN-step> | <stage> ..."
[[ $EUID -eq 0 ]] || die "must run as root (sudo)"
if ! grep -qa "Raspberry Pi" /proc/device-tree/model 2>/dev/null && [[ "${FORCE:-0}" != 1 ]]; then
    die "this doesn't look like a Raspberry Pi; refusing (FORCE=1 to override)"
fi

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# pi-gen's on_chroot runs a heredoc inside the image's chroot. Here the running system is the
# target, so just run it.
on_chroot() { bash -e; }
export -f on_chroot
export ROOTFS_DIR=""

APT_UPDATED=0
apt_install() {
    local packages
    packages="$(sed -f "${REPO}/scripts/remove-comments.sed" < "$1")"
    [[ -n "${packages//[[:space:]]/}" ]] || return 0
    if [[ $APT_UPDATED == 0 ]]; then
        apt-get update
        APT_UPDATED=1
    fi
    # shellcheck disable=SC2086  # word splitting is the point: one package per word
    apt-get install -y "${@:2}" $packages
}

apply_step() {
    local step_dir="$1" prefixes i
    echo "=== ${step_dir#"${REPO}/"}"
    pushd "$step_dir" > /dev/null
    mapfile -t prefixes < <(find . -maxdepth 1 -name '[0-9][0-9]-*' -printf '%f\n' | cut -c1-2 | sort -u)
    for i in "${prefixes[@]}"; do
        if [[ -f "${i}-debconf" ]]; then
            echo "--- ${i}-debconf"
            debconf-set-selections < "${i}-debconf"
        fi
        if [[ -f "${i}-packages-nr" ]]; then
            echo "--- ${i}-packages-nr"
            apt_install "${i}-packages-nr" --no-install-recommends
        fi
        if [[ -f "${i}-packages" ]]; then
            echo "--- ${i}-packages"
            apt_install "${i}-packages"
        fi
        if [[ -d "${i}-patches" ]]; then
            echo "--- ${i}-patches SKIPPED (image-only)"
        fi
        if [[ -x "${i}-run.sh" ]]; then
            echo "--- ${i}-run.sh"
            "./${i}-run.sh"
        elif [[ -f "${i}-run.sh" ]]; then
            echo "--- ${i}-run.sh SKIPPED (not executable, as pi-gen would)"
        fi
        if [[ -f "${i}-run-chroot.sh" ]]; then
            echo "--- ${i}-run-chroot.sh"
            bash -e < "${i}-run-chroot.sh"
        fi
    done
    popd > /dev/null
}

for arg in "$@"; do
    target="$(cd "${REPO}" && realpath -e -- "${arg}" 2>/dev/null)" || die "no such step or stage: ${arg}"
    rel="${target#"${REPO}/"}"
    stage="${rel%%/*}"
    allowed=0
    for s in "${ALLOWED_STAGES[@]}"; do [[ "$stage" == "$s" ]] && allowed=1; done
    [[ $allowed == 1 ]] || die "${arg}: only ${ALLOWED_STAGES[*]} can be applied to a live system"

    if [[ "$rel" == "$stage" ]]; then
        # A whole stage: every NN-* step directory, in order
        mapfile -t steps < <(find "$target" -mindepth 1 -maxdepth 1 -type d -name '[0-9][0-9]-*' | sort)
        for step in "${steps[@]}"; do apply_step "$step"; done
    else
        [[ -d "$target" ]] || die "${arg} is not a step directory"
        apply_step "$target"
    fi
done

systemctl daemon-reload
# Make changed udev names (/dev/gps-internal, /dev/pps-gps) appear without a reboot
udevadm control --reload
udevadm trigger --subsystem-match=tty --subsystem-match=pps --settle
echo ""
echo "Done. Restart what changed (e.g. 'systemctl restart gpsd', which re-runs configure-gps first)"
echo "or reboot. Boot config changes (config.txt) need a reboot."
