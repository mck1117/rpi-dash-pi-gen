#!/bin/bash -e

# /etc/dash-build-id: which image this is, unique per build and per exported image. dash-init
# keys the dev-mode overlay layer with it (/data/overlay/<build id>/), so a newly flashed or
# updated image starts with an empty dev layer instead of an old one shadowing its files. The
# -dash and -dash-dev images are different roots, so each gets its own.
#
# Image name and suffix, export time (UTC), then the git commit it was built from.
BUILD_ID="${IMG_DATE}${IMG_SUFFIX}-$(date -u +%H%M%S)-${GIT_HASH:0:12}"
echo "${BUILD_ID}" > "${ROOTFS_DIR}/etc/dash-build-id"
# For the update file (06-dash-update), made after the image is unmounted
echo "${BUILD_ID}" > "${STAGE_WORK_DIR}/dash-build-id"
echo "dash build id: ${BUILD_ID}"
