#!/bin/bash -e

# stage2-dash-hw ends by deleting apt's package lists (99-clean-apt), and pi-gen's package
# steps only run "apt-get install", so fetch them again before 01-dev-tools installs anything.
on_chroot << CHROOT
	apt-get update
CHROOT
