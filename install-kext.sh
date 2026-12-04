#!/bin/sh
# Install our kexts and rebuild the auxiliary kernel collection (run as root).
set -eu
cd "$(dirname "$0")"
kc=/Library/KernelCollections/AuxiliaryKernelExtensions.kc

rm -rf /Library/Extensions/NGXe.kext # merged into NootedYellow (formerly NootedGreen)
rm -rf /Library/Extensions/NootedGreen.kext # renamed to NootedYellow
for k in kext/build/IVSHMEM; do
  n=$(basename $k).kext
  rm -rf /Library/Extensions/$n
  cp -R $k.kext /Library/Extensions/
  chown -R root:wheel /Library/Extensions/$n
done

# AMFIPass (lets MTLCompilerService load the Mod-signed WhateverXe compiler
# adapter) only lists kpi.private without importing from it, but kmutil
# refuses that dependency for the aux collection.
# Keep only our kexts in /Library/Extensions: kernelmanagerd rebuilds the aux
# collection from everything there and pulled in WhateverGreen once.
if [ -d kext/AMFIPass.kext ]; then
  rm -rf /Library/Extensions/AMFIPass.kext
  cp -R kext/AMFIPass.kext /Library/Extensions/
  plutil -remove OSBundleLibraries.com\\.apple\\.kpi\\.private \
    /Library/Extensions/AMFIPass.kext/Contents/Info.plist 2>/dev/null || true
  chown -R root:wheel /Library/Extensions/AMFIPass.kext
fi

kexts=""
for k in Lilu AMFIPass NootedYellow AppleIntelTGLGraphics IVSHMEM; do
  kexts="$kexts -p /Library/Extensions/$k.kext"
done

kmutil create -a x86_64 -V release -n aux -x \
  -B /System/Library/KernelCollections/BootKernelExtensions.kc \
  -S /System/Library/KernelCollections/SystemKernelExtensions.kc \
  -A "$kc.new" $kexts

[ -e "$kc" ] && cp -p "$kc" "$kc.prev"
mv -f "$kc.new" "$kc"
/usr/sbin/kcditto
kmutil inspect -V release -A "$kc" --show-kext-uuids
