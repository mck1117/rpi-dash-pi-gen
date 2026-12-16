# remove stuff we don't need

on_chroot << EOF
    # systemd-timesyncd: chrony replaces it (installing chrony should already have removed it)
    apt remove avahi* wpasupplicant cloud-init systemd-timesyncd -y

    # No swap on an appliance: 4GB is plenty, and under memory pressure an OOM-kill and service
    # restart beats the dash stalling. rpi-swap's default zram+file mode also parks a 2GB file on
    # the eMMC (created on first boot) and writes idle pages to it every few hours.
    # Purge (not remove) so /etc/rpi/swap.conf goes too; nothing else depends on these.
    apt purge rpi-swap rpi-loop-utils systemd-zram-generator -y

    # Large packages that come in only as Recommends, which nothing on the dash uses:
    #   mesa-vulkan-drivers  150MB; libvulkan1 recommends it. The dash renders with GLES.
    #   iso-codes            22MB of country/language tables; python3-apt recommends it.
    #   sq                   20MB Sequoia OpenPGP CLI; dpkg-dev (from build-essential) recommends it.
    # Recommends are only pulled in at install time, so apt won't put these back on upgrade.
    apt purge mesa-vulkan-drivers iso-codes sq -y
    apt autoremove --purge -y
EOF
