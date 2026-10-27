#!/bin/sh
# Build NGCompilerAccess.kext on macOS with the Command Line Tools.
#   build.sh <dir with Lilu Headers/ + Library/ and MacKernelSDK/>
set -eu
cd "$(dirname "$0")"
LILU=$1
SDK=$(xcrun --show-sdk-path)
OUT=build/NGCompilerAccess.kext
rm -rf build
mkdir -p "$OUT/Contents/MacOS"
KFLAGS="-arch x86_64 -O2 -mkernel -nostdlib -fno-builtin -fno-stack-protector \
  -DKERNEL -DKERNEL_PRIVATE -DDRIVER_PRIVATE -DAPPLE -DNeXT \
  -DPRODUCT_NAME=NGCompilerAccess -DMODULE_VERSION=1.0.0 -DLILU_KEXTPATCH_SUPPORT \
  -isysroot $SDK -I$LILU/MacKernelSDK/Headers -I$LILU -mmacosx-version-min=11.0"
clang $KFLAGS -c kmod_info.c -o build/kmod_info.o
clang++ $KFLAGS -std=c++17 -Wall -Wno-deprecated-declarations -Wno-unused-variable \
  -fapple-kext -fno-rtti -fno-exceptions \
  -Xlinker -kext -L$LILU/MacKernelSDK/Library/x86_64 -lkmod -lkmodc++ -lcc_kext \
  -o "$OUT/Contents/MacOS/NGCompilerAccess" \
  start.cpp access.cpp "$LILU/Library/plugin_start.cpp" build/kmod_info.o
cp Info.plist "$OUT/Contents/Info.plist"
codesign -f -s - "$OUT"
echo "built $OUT"
