#!/bin/bash -e

IMG_FILE="${STAGE_WORK_DIR}/${IMG_FILENAME}${IMG_SUFFIX}.img"

unmount_image "${IMG_FILE}"

rm -f "${IMG_FILE}"

rm -rf "${ROOTFS_DIR}"
mkdir -p "${ROOTFS_DIR}"

# The dash's A/B layout (see PLATFORM.md): GPT, like Raspberry Pi's own A/B images (rpi-image-gen's
# image/gpt/ab_userdata).
#
#   1 dash-autoboot   FAT   autoboot.txt only: which boot partition the bootloader uses
#   2 dash-boot-a     FAT   slot A: kernel, firmware, config.txt, cmdline.txt
#   3 dash-boot-b     FAT   slot B: empty until the first update (dash-update writes it)
#   4 dash-root-a     ext4  slot A's root
#   5 dash-root-b     ext4  slot B's root: empty until the first update
#   6 dash-data       ext4  /data, shared; grown to fill the eMMC on first boot
#                           (stage2-dash-hw/07-resize-data)
#
# Everything finds partitions by these names (PARTLABEL), so an image isn't tied to the card it was
# made for. The bootloader goes by number: autoboot.txt here, and dash-update, rely on 2 and 3.
if [ -z "${ROOT_SIZE_MB}" ] || [ "${DATA_SIZE_MB:-0}" -eq 0 ]; then
	echo "ERROR: the A/B layout needs ROOT_SIZE_MB and DATA_SIZE_MB (config)"
	exit 1
fi

# All partition sizes and starts will be aligned to this size
ALIGN="$((8 * 1024 * 1024))"
align() { echo "$((($1 * 1024 * 1024 + ALIGN - 1) / ALIGN * ALIGN))"; }

AUTOBOOT_PART_SIZE="$(align 32)"
BOOT_PART_SIZE="$(align "${BOOT_SIZE_MB}")"
ROOT_PART_SIZE="$(align "${ROOT_SIZE_MB}")"
DATA_PART_SIZE="$(align "${DATA_SIZE_MB}")"

# The space root doesn't use stays unwritten in the image file (sparse; trimmed again in
# 05-finalise), so it costs nothing in the download or a bmap flash. export-image still upgrades
# packages inside it, hence the headroom check.
ROOT_SIZE=$(du -x --apparent-size -s "${EXPORT_ROOTFS_DIR}" --exclude var/cache/apt/archives --exclude boot/firmware --block-size=1 | cut -f 1)
if [ "$((ROOT_SIZE + 300 * 1024 * 1024))" -gt "${ROOT_PART_SIZE}" ]; then
	echo "ERROR: root filesystem ($((ROOT_SIZE / 1024 / 1024))MiB) plus 300MiB working space doesn't fit ROOT_SIZE_MB=${ROOT_SIZE_MB}"
	exit 1
fi

if [ "$BOOT_PART_SIZE" -lt 134742016 ]; then
	FAT_SIZE=16
else
	FAT_SIZE=32
fi

# One ALIGN before the first partition, and one after the last for the backup GPT
truncate -s "$((ALIGN + AUTOBOOT_PART_SIZE + 2 * BOOT_PART_SIZE + 2 * ROOT_PART_SIZE + DATA_PART_SIZE + ALIGN))" "${IMG_FILE}"

parted --script "${IMG_FILE}" mklabel gpt
PART_START="${ALIGN}"
add_partition() { # name, filesystem (which sets the type), size
	parted --script "${IMG_FILE}" unit B mkpart "$1" "$2" "${PART_START}" "$((PART_START + $3 - 1))"
	PART_START="$((PART_START + $3))"
}
add_partition dash-autoboot fat16 "${AUTOBOOT_PART_SIZE}"
add_partition dash-boot-a "fat${FAT_SIZE}" "${BOOT_PART_SIZE}"
add_partition dash-boot-b "fat${FAT_SIZE}" "${BOOT_PART_SIZE}"
add_partition dash-root-a ext4 "${ROOT_PART_SIZE}"
add_partition dash-root-b ext4 "${ROOT_PART_SIZE}"
add_partition dash-data ext4 "${DATA_PART_SIZE}"
# As Raspberry Pi's A/B images mark the partitions the bootloader reads
for part in 1 2 3; do
	parted --script "${IMG_FILE}" set "${part}" legacy_boot on
done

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
AUTOBOOT_DEV="${LOOP_DEV}p1"
BOOT_DEV="${LOOP_DEV}p2"
ROOT_DEV="${LOOP_DEV}p4"
DATA_DEV="${LOOP_DEV}p6"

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

# Which slot boots: A, and B for one boot after "reboot '0 tryboot'". dash-update swaps the two
# numbers in place to commit an update, so this must stay exactly the text it writes.
mkdosfs -n AUTOBOOT -F 16 -v "$AUTOBOOT_DEV" > /dev/null
AUTOBOOT_DIR="$(mktemp -d)"
mount -v "$AUTOBOOT_DEV" "${AUTOBOOT_DIR}" -t vfat
printf '[all]\ntryboot_a_b=1\nboot_partition=2\n[tryboot]\nboot_partition=3\n' > "${AUTOBOOT_DIR}/autoboot.txt"
umount "${AUTOBOOT_DIR}"
rmdir "${AUTOBOOT_DIR}"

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

# Empty: dash-init fills /data on first boot
# 4K blocks regardless of the small starting size (mke2fs would pick 1K), since it's grown
# to the whole eMMC
mke2fs -q -t ext4 -T default -b 4096 -L dashdata "$DATA_DEV" > /dev/null

mount -v "$ROOT_DEV" "${ROOTFS_DIR}" -t ext4
mkdir -p "${ROOTFS_DIR}/boot/firmware"
mount -v "$BOOT_DEV" "${ROOTFS_DIR}/boot/firmware" -t vfat

rsync -rtx "${EXPORT_ROOTFS_DIR}/boot/firmware/" "${ROOTFS_DIR}/boot/firmware/"
