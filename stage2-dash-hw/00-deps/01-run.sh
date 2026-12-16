# remove stuff we don't need

on_chroot << EOF
    # systemd-timesyncd: chrony replaces it (installing chrony should already have removed it)
    apt remove avahi* wpasupplicant cloud-init systemd-timesyncd -y

    # No swap on an appliance: 4GB is plenty, and under memory pressure an OOM-kill and service
    # restart beats the dash stalling. rpi-swap's default zram+file mode also parks a 2GB file on
    # the eMMC (created on first boot) and writes idle pages to it every few hours.
    # Purge (not remove) so /etc/rpi/swap.conf goes too; nothing else depends on these.
    apt purge rpi-swap rpi-loop-utils systemd-zram-generator -y

    # Packages that come in only as Recommends, which the dash doesn't use (purging one that
    # isn't installed is a no-op):
    #   mesa-vulkan-drivers  150MB; libvulkan1 recommends it. The dash renders with GLES.
    #   iso-codes            22MB of country/language tables; python3-apt recommends it.
    #   sq                   20MB Sequoia OpenPGP CLI; dpkg-dev recommends it.
    #   rpi-eeprom           Bootloader EEPROM updates; raspberrypi-sys-mods recommends it.
    #                        With it go raspi-utils (full Perl, for its device-tree tools),
    #                        binutils and pycryptodome, ~100MB. The car's image doesn't update
    #                        its own bootloader: that's done on the bench, with the -dash-dev
    #                        image or "apply-on-pi.sh stage3-dash-dev".
    #   ssh-import-id        Fetches SSH keys from GitHub/Launchpad; raspberrypi-sys-mods
    #                        recommends it. In stage3-dash-dev.
    # Recommends are only pulled in at install time, so apt won't put these back on upgrade.
    apt purge mesa-vulkan-drivers iso-codes sq rpi-eeprom ssh-import-id -y
    # By default autoremove also keeps anything an installed package merely Suggests, which
    # would keep full Perl (suggested by debconf, adduser, perl-base) and binutils (suggested by
    # python3.13) after rpi-eeprom goes. Only Depends and Recommends count here.
    apt autoremove --purge -y -o APT::AutoRemove::SuggestsImportant=false
EOF
