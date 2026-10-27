#!/bin/sh
# WhateverXe-Graphics' impostor.dylib translates Tahoe's render pipeline
# descriptor layout for the TGL UMD, but only on build 25G241. Its real ABI
# guards (class sizes, type encodings, native IMP bytes) are kept, so drop just
# the kern.osversion gate. Without the translation the UMD reads rasterization
# as disabled and emits 3DSTATE_CLIP REJECT_ALL for every draw. (run as root)
set -eu
B=/Library/GPUBundles/AppleIntelTGLGraphicsMTLDriver.bundle
F=$B/Contents/MacOS/impostor.dylib
case $(xxd -s 0xdc9 -l 2 -p "$F") in
  9090) echo "already patched"; exit 0 ;;
  75b4) ;;
  *) echo "unexpected impostor.dylib"; exit 1 ;;
esac
cp -n "$F" /Users/Shared/impostor.dylib.wex-orig
printf '\220\220' | dd of="$F" bs=1 seek=$((0xdc9)) conv=notrunc 2>/dev/null
codesign -f -s - "$B"
echo patched
