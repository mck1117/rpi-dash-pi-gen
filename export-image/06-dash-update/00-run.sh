#!/bin/bash -e

# The update file, deploy/<image name>.update: what the dash's web page takes to update a dash
# without flashing it. The image's boot and root partitions (slot A's), compressed, after a
# manifest with their checksums; the format is documented in, and installed by, dash-update
# (stage2-dash-hw/11-update). Made from the finished image, so after 05-finalise has unmounted it.

IMG_FILE="${STAGE_WORK_DIR}/${IMG_FILENAME}${IMG_SUFFIX}.img"
OUT_FILE="${DEPLOY_DIR}/${IMG_FILENAME}${IMG_SUFFIX}.update"
WORK="${STAGE_WORK_DIR}/dash-update"

rm -f "${OUT_FILE}"
if [ ! -e "${EXPORT_ROOTFS_DIR}/usr/lib/systemd/system/raydash-web.service" ]; then
	# A dash would try it, find nothing to confirm it with, and go back
	echo "WARNING: this image has no dash in it (stage2-dash-hw/10-raydash): not making an update file" >&2
	exit 0
fi

rm -rf "${WORK}"
mkdir -p "${WORK}"

# The named partition, uncompressed, on stdout. parted's lines are number:start:end:size:fs:name:flags;
extract() {
	local start size
	IFS=: read -r start size < <(parted -ms "${IMG_FILE}" unit B print |
		awk -F: -v name="$1" '$6 == name { sub(/B$/, "", $2); sub(/B$/, "", $4); print $2 ":" $4 }')
	[ -n "${size}" ] || { echo "ERROR: no partition $1 in ${IMG_FILE}" >&2; return 1; }
	dd if="${IMG_FILE}" bs=4M iflag=skip_bytes,count_bytes,fullblock skip="${start}" count="${size}" status=none
}

manifest_entry() { # image name, partition name
	local size sha256
	size="$(extract "$2" | wc -c)"
	sha256="$(extract "$2" | sha256sum | cut -d' ' -f1)"
	printf '"%s": {"size": %s, "sha256": "%s"}' "$1" "${size}" "${sha256}"
}

set -o pipefail
BOOT_ENTRY="$(manifest_entry boot dash-boot-a)"
ROOT_ENTRY="$(manifest_entry root dash-root-a)"
printf '{"format": 1, "compatible": "cm5-dash", "version": "%s", "images": {%s, %s}}\n' \
	"$(cat "${STAGE_WORK_DIR}/dash-build-id")" "${BOOT_ENTRY}" "${ROOT_ENTRY}" > "${WORK}/manifest.json"
extract dash-boot-a | pigz -n -"${COMPRESSION_LEVEL}" > "${WORK}/boot.img.gz"
extract dash-root-a | pigz -n -"${COMPRESSION_LEVEL}" > "${WORK}/root.img.gz"

# The manifest first: it's read as it arrives
tar --format=ustar --owner=0 --group=0 --numeric-owner -cf "${OUT_FILE}" -C "${WORK}" \
	manifest.json boot.img.gz root.img.gz
rm -rf "${WORK}"
echo "Update file: ${OUT_FILE} ($(du -h "${OUT_FILE}" | cut -f1))"
