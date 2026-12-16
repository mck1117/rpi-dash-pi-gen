#!/bin/bash -e

IMG_FILE="${STAGE_WORK_DIR}/${IMG_FILENAME}${IMG_SUFFIX}.img"

unmount_image "${IMG_FILE}"

rm -f "${IMG_FILE}"

rm -rf "${ROOTFS_DIR}"
mkdir -p "${ROOTFS_DIR}"

BOOT_SIZE="$((BOOT_SIZE_MB * 1024 * 1024))"
ROOT_SIZE=$(du -x --apparent-size -s "${EXPORT_ROOTFS_DIR}" --exclude var/cache/apt/archives --exclude boot/firmware --block-size=1 | cut -f 1)

# All partition sizes and starts will be aligned to this size
ALIGN="$((8 * 1024 * 1024))"
# Add this much space to the calculated file size. This allows for
# some overhead (since actual space usage is usually rounded up to the
# filesystem block size) and gives some free space on the resulting
# image.
ROOT_MARGIN="$(echo "($ROOT_SIZE * 0.2 + 200 * 1024 * 1024) / 1" | bc)"

BOOT_PART_START=$((ALIGN))
BOOT_PART_SIZE=$(((BOOT_SIZE + ALIGN - 1) / ALIGN * ALIGN))
ROOT_PART_START=$((BOOT_PART_START + BOOT_PART_SIZE))
if [ -n "${ROOT_SIZE_MB}" ]; then
	# Fixed-size root (the dash's read-only root). The space it doesn't use stays unwritten in
	# the image file (sparse; trimmed again in 05-finalise), so it costs nothing in the download
	# or a bmap flash. export-image still upgrades packages inside it, hence the headroom check.
	ROOT_PART_SIZE=$(((ROOT_SIZE_MB * 1024 * 1024 + ALIGN - 1) / ALIGN * ALIGN))
	if [ "$((ROOT_SIZE + 300 * 1024 * 1024))" -gt "${ROOT_PART_SIZE}" ]; then
		echo "ERROR: root filesystem ($((ROOT_SIZE / 1024 / 1024))MiB) plus 300MiB working space doesn't fit ROOT_SIZE_MB=${ROOT_SIZE_MB}"
		exit 1
	fi
else
	ROOT_PART_SIZE=$(((ROOT_SIZE + ROOT_MARGIN + ALIGN  - 1) / ALIGN * ALIGN))
fi
# Optional third partition (the dash's /data), made small here and grown to fill the disk on
# first boot (stage2-dash-hw/07-resize-data).
DATA_PART_START=$((ROOT_PART_START + ROOT_PART_SIZE))
DATA_PART_SIZE=$(((${DATA_SIZE_MB:-0} * 1024 * 1024 + ALIGN - 1) / ALIGN * ALIGN))
IMG_SIZE=$((DATA_PART_START + DATA_PART_SIZE))

if [ "$BOOT_PART_SIZE" -lt 134742016 ]; then
	FAT_SIZE=16
else
	FAT_SIZE=32
fi

truncate -s "${IMG_SIZE}" "${IMG_FILE}"

parted --script "${IMG_FILE}" mklabel msdos
# fat16/fat32 gives the partition type to match the filesystem (0x0e or 0x0c, both LBA)
parted --script "${IMG_FILE}" unit B mkpart primary "fat${FAT_SIZE}" "${BOOT_PART_START}" "$((BOOT_PART_START + BOOT_PART_SIZE - 1))"
parted --script "${IMG_FILE}" unit B mkpart primary ext4 "${ROOT_PART_START}" "$((ROOT_PART_START + ROOT_PART_SIZE - 1))"
if [ "${DATA_PART_SIZE}" -gt 0 ]; then
	parted --script "${IMG_FILE}" unit B mkpart primary ext4 "${DATA_PART_START}" "$((DATA_PART_START + DATA_PART_SIZE - 1))"
fi
# parted >= 3.7 leaves the MBR boot code zeroed, and parted <= 3.6 (as used by
# the first-boot resize) then rewrites the MBR with a new disk ID, breaking
# PARTUUID. Any non-zero first byte avoids that, so write a minimal x86 stub
# that halts if BIOS-booted: cli; hlt; jmp $-1 (fa f4 eb fd)
printf '\xfa\xf4\xeb\xfd' | dd of="${IMG_FILE}" conv=notrunc status=none

echo "Creating loop device..."
cnt=0
until ensure_next_loopdev && LOOP_DEV="$(losetup --show --find --partscan "$IMG_FILE")"; do
	if [ $cnt -lt 5 ]; then
		cnt=$((cnt + 1))
		echo "Error in losetup.  Retrying..."
		sleep 5
	else
		echo "ERROR: losetup failed; exiting"
		exit 1
	fi
done

ensure_loopdev_partitions "$LOOP_DEV"
BOOT_DEV="${LOOP_DEV}p1"
ROOT_DEV="${LOOP_DEV}p2"
DATA_DEV="${LOOP_DEV}p3"

# No journal on root: the dash mounts it read-only under an overlay (dash-init), so it's only
# ever written here, during the build. That saves the journal's space and the zeros it's
# initialised with.
ROOT_FEATURES="^has_journal,^huge_file"
# 64bit is disabled for compatibility with SD card copiers and other tools
# that may use an older e2fsprogs. Only disable features this mke2fs knows.
DISABLE_FEATURES=(64bit)
for FEATURE in "${DISABLE_FEATURES[@]}"; do
	if grep -q "$FEATURE" /etc/mke2fs.conf; then
		ROOT_FEATURES="^$FEATURE,$ROOT_FEATURES"
	fi
done

# FAT16 is limited to 65524 clusters, so 512 byte clusters only fit up to
# ~32MB. Let mkdosfs pick the cluster size for anything larger.
if [ "$FAT_SIZE" = 32 ] || [ "$BOOT_PART_SIZE" -lt $((65524 * 512)) ]; then
	CLUSTER_OPTS=(-s 1)
else
	CLUSTER_OPTS=()
fi

mkdosfs -n bootfs -F "$FAT_SIZE" "${CLUSTER_OPTS[@]}" -v "$BOOT_DEV" > /dev/null

STAGING="${STAGE_WORK_DIR}/export-root-staging"
rm -rf "${STAGING}"
cp -alx "${EXPORT_ROOTFS_DIR}" "${STAGING}"
if [ -d "${STAGING}/boot/firmware" ]; then
	find "${STAGING}/boot/firmware" -mindepth 1 -delete
fi
if [ -d "${STAGING}/var/cache/apt/archives" ]; then
	find "${STAGING}/var/cache/apt/archives" -mindepth 1 -delete
fi
mke2fs -q -t ext4 -L rootfs -O "$ROOT_FEATURES" -d "${STAGING}" "$ROOT_DEV" > /dev/null
rm -rf "${STAGING}"

if [ "${DATA_PART_SIZE}" -gt 0 ]; then
	# Empty: dash-init fills /data on first boot
	# 4K blocks regardless of the small starting size (mke2fs would pick 1K), since it's grown
	# to the whole eMMC
	mke2fs -q -t ext4 -T default -b 4096 -L dashdata "$DATA_DEV" > /dev/null
fi

mount -v "$ROOT_DEV" "${ROOTFS_DIR}" -t ext4
mkdir -p "${ROOTFS_DIR}/boot/firmware"
mount -v "$BOOT_DEV" "${ROOTFS_DIR}/boot/firmware" -t vfat

rsync -rtx "${EXPORT_ROOTFS_DIR}/boot/firmware/" "${ROOTFS_DIR}/boot/firmware/"
