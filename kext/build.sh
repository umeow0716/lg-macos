#!/bin/sh
# Build IVSHMEM.kext on macOS with the Command Line Tools.
set -eu
cd "$(dirname "$0")"
SDK=$(xcrun --show-sdk-path)
OUT=build/IVSHMEM.kext
rm -rf build
mkdir -p "$OUT/Contents/MacOS"
FLAGS="-arch x86_64 -O2 -mkernel -nostdlib -fno-builtin \
  -DKERNEL -DKERNEL_PRIVATE -DDRIVER_PRIVATE -DAPPLE -DNeXT -isysroot $SDK \
  -I$SDK/System/Library/Frameworks/Kernel.framework/Headers -mmacosx-version-min=11.0"
clang $FLAGS -c kmod_info.c -o build/kmod_info.o
clang++ -arch x86_64 -std=c++17 -O2 -Wall -Wno-deprecated-declarations \
  -mkernel -fapple-kext -nostdlib -fno-builtin -fno-rtti -fno-exceptions \
  -DKERNEL -DKERNEL_PRIVATE -DDRIVER_PRIVATE -DAPPLE -DNeXT \
  -isysroot "$SDK" \
  -I"$SDK/System/Library/Frameworks/Kernel.framework/Headers" \
  -mmacosx-version-min=11.0 \
  -Xlinker -kext -lkmod -lkmodc++ -lcc_kext \
  -o "$OUT/Contents/MacOS/IVSHMEM" IVSHMEM.cpp build/kmod_info.o
cp Info.plist "$OUT/Contents/Info.plist"
codesign -f -s - "$OUT"
echo "built $OUT"
