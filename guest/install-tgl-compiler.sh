#!/bin/sh
# Patch the TGL shader compiler into the sealed system volume and bless a new
# boot snapshot (run as root, takes effect after reboot).
set -eu
cd "$(dirname "$0")"

# undo the earlier GPUBundles experiment: drivers load the registered plugin
for d in /Library/GPUBundles /Library/Extensions; do
  exe=$d/AppleIntelTGLGraphicsMTLDriver.bundle/Contents/MacOS/AppleIntelTGLGraphicsMTLDriver
  if [ -f "$exe.orig" ]; then
    mv -f "$exe.orig" "$exe"
    codesign -f -s - "$d/AppleIntelTGLGraphicsMTLDriver.bundle"
  fi
done
rm -rf /Library/GPUBundles/AppleIntelGraphicsShared.bundle

dev=$(diskutil info / | awk '/Device Node/ {print $3}' | sed 's/s[0-9]*$//')
mnt=/System/Volumes/Update/mnt1
mkdir -p "$mnt"
mount | grep -q " $mnt " || mount -o nobrowse -t apfs "$dev" "$mnt"
python3 build-tgl-compiler.py "$mnt"
bless --folder "$mnt/System/Library/CoreServices" --bootefi --create-snapshot
echo "snapshot blessed; reboot to activate"
