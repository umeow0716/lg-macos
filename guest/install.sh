#!/bin/sh
# Boot-time TGL accelerator start and WindowServer CoreAnimation patch (run as root).
set -eu
cd "$(dirname "$0")"
mkdir -p /usr/local/libexec
install -m 755 -o root -g wheel ngreen-tgl-load.sh ngreen-wspatch.sh /usr/local/libexec/
install -m 644 -o root -g wheel ngreen_wspatch.py /usr/local/libexec/
install -m 644 -o root -g wheel io.ngreen.tgl-load.plist io.ngreen.wspatch.plist /Library/LaunchDaemons/
