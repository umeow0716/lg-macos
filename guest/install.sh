#!/bin/sh
# Boot-time TGL accelerator start and WindowServer CoreAnimation patch (run as root).
set -eu
cd "$(dirname "$0")"
# Helpers from before the NootedGreen -> NootedYellow rename.
for l in io.ngreen.tgl-load io.ngreen.wspatch; do
  [ -e /Library/LaunchDaemons/$l.plist ] || continue
  launchctl bootout system/$l 2>/dev/null || true
  rm -f /Library/LaunchDaemons/$l.plist
done
rm -f /usr/local/libexec/ngreen-tgl-load.sh /usr/local/libexec/ngreen-wspatch.sh /usr/local/libexec/ngreen_wspatch.py
mkdir -p /usr/local/libexec
install -m 755 -o root -g wheel nyellow-tgl-load.sh nyellow-wspatch.sh /usr/local/libexec/
install -m 644 -o root -g wheel nyellow_wspatch.py /usr/local/libexec/
install -m 644 -o root -g wheel dev.umeow0716.nyellow.tgl-load.plist dev.umeow0716.nyellow.wspatch.plist /Library/LaunchDaemons/
