# remove stuff we don't need

on_chroot << EOF
    # systemd-timesyncd: chrony replaces it (installing chrony should already have removed it)
    apt remove avahi* wpasupplicant cloud-init systemd-timesyncd -y

    # No swap on an appliance: 4GB is plenty, and under memory pressure an OOM-kill and service
    # restart beats the dash stalling. rpi-swap's default zram+file mode also parks a 2GB file on
    # the eMMC (created on first boot) and writes idle pages to it every few hours.
    # Purge (not remove) so /etc/rpi/swap.conf goes too; nothing else depends on these.
    apt purge rpi-swap rpi-loop-utils systemd-zram-generator -y
EOF
