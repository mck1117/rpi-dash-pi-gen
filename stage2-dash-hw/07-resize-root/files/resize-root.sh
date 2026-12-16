#!/bin/sh
# Grow the partition holding / to the end of its disk, then grow ext4 to match, online.
set -eu

# Resolve via the mounted device number: findmnt/df can report /dev/root, which has no node.
SYS="$(readlink -f "/sys/dev/block/$(mountpoint -d /)")"
PART_NUM="$(cat "$SYS/partition")"
PART="/dev/$(basename "$SYS")"
DISK="/dev/$(basename "$(dirname "$SYS")")"

echo "Growing ${DISK} partition ${PART_NUM} (${PART}) to fill the disk"

# ", +" keeps the start and takes all following free space. --no-reread skips sfdisk's
# refusal to touch an in-use disk; partx then resizes the live partition in the kernel
# (BLKPG_RESIZE_PARTITION), which works while it is mounted, unlike a full reread.
echo ', +' | sfdisk --no-reread --no-tell-kernel -N "$PART_NUM" "$DISK"
partx -u -n "$PART_NUM" "$DISK"

resize2fs "$PART"

# Done: drop the trigger so this (a no-op now anyway) doesn't run on later boots.
sed -i 's/ resize\b//' /boot/firmware/cmdline.txt
systemctl --no-reload disable resize-root.service
