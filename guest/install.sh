#!/bin/sh
# Boot-time TGL accelerator start (run as root).
set -eu
cd "$(dirname "$0")"
mkdir -p /usr/local/libexec
install -m 755 -o root -g wheel ngreen-tgl-load.sh /usr/local/libexec/
install -m 644 -o root -g wheel io.ngreen.tgl-load.plist /Library/LaunchDaemons/
