#!/bin/sh
# Install IVSHMEM.kext and rebuild the auxiliary kernel collection (run as root).
set -eu
cd "$(dirname "$0")"
kc=/Library/KernelCollections/AuxiliaryKernelExtensions.kc

rm -rf /Library/Extensions/IVSHMEM.kext
cp -R kext/build/IVSHMEM.kext /Library/Extensions/
chown -R root:wheel /Library/Extensions/IVSHMEM.kext

kexts=""
for k in Lilu NootedGreen AppleIntelTGLGraphics IVSHMEM; do
  kexts="$kexts -p /Library/Extensions/$k.kext"
done

kmutil create -a x86_64 -V release -n aux -x \
  -B /System/Library/KernelCollections/BootKernelExtensions.kc \
  -S /System/Library/KernelCollections/SystemKernelExtensions.kc \
  -A "$kc.new" $kexts

cp -p "$kc" "$kc.pre-ivshmem"
mv -f "$kc.new" "$kc"
/usr/sbin/kcditto
kmutil inspect -V release -A "$kc" --show-kext-uuids
