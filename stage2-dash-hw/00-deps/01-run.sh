# remove stuff we don't need

on_chroot << EOF
    # systemd-timesyncd: chrony replaces it (installing chrony should already have removed it)
    apt remove modemmanager avahi* bluez* wpasupplicant cloud-init systemd-timesyncd -y
EOF
