#!/bin/sh
# Build looking-glass-host for macOS with the Command Line Tools (no cmake).
set -eu
cd "$(dirname "$0")"
LG=$PWD/looking-glass
OUT=$PWD/build/host
rm -rf "$OUT"
mkdir -p "$OUT/obj" "$OUT/include"

printf 'const char * BUILD_VERSION = "%s-macos";\n' "$(cat "$LG/VERSION")" > "$OUT/version.c"
printf '#define LG_VERSION_STR "%s-macos"\n#define LG_CURRENT_YEAR %s\n' \
  "$(cat "$LG/VERSION")" "$(date +%Y)" > "$OUT/include/version.h"
mkdir -p "$OUT/include/dynamic"
cat > "$OUT/include/dynamic/capture.h" <<'EOF'
#include "interface/capture.h"

extern CaptureInterface * CaptureInterfaces[];

#define LG_CAPTURE_COUNT 1
EOF
cat > "$OUT/capture.c" <<'EOF'
#include "interface/capture.h"
#include <stddef.h>

extern CaptureInterface Capture_SCK;

const CaptureInterface * CaptureInterfaces[] =
{
  &Capture_SCK,
  NULL
};
EOF

CFLAGS="-arch x86_64 -O3 -g -DNDEBUG -std=gnu11 -mmacosx-version-min=14.0 \
  -Wall -Wno-unused-function -ffast-math \
  -I$LG/common/include -I$LG/host/include -I$OUT/include \
  -I$LG/repos/LGMP/lgmp/include -I$LG/repos/LGProtocol/include"

SOURCES="
  $OUT/version.c $OUT/capture.c
  $LG/host/src/app.c $LG/host/src/downsample_parser.c $LG/host/src/input.c
  $LG/host/platform/Darwin/src/platform.c
  $LG/repos/LGMP/lgmp/src/host.c $LG/repos/LGMP/lgmp/src/client.c
  $LG/repos/LGMP/lgmp/src/status.c $LG/repos/LGMP/lgmp/src/spmc.c
  $LG/repos/LGMP/lgmp/src/stream.c
"
for f in appstrings stringutils stringlist option framebuffer KVMFR \
         countedbuffer rects runningavg ringbuffer vector cpuinfo debug ll; do
  SOURCES="$SOURCES $LG/common/src/$f.c"
done
for f in "$LG"/common/src/platform/darwin/*.c; do
  SOURCES="$SOURCES $f"
done

OBJS=""
for src in $SOURCES; do
  obj="$OUT/obj/$(echo "$src" | sed "s|$LG/||; s|$OUT/||; s|/|_|g").o"
  clang $CFLAGS -I"$(dirname "$src")" -I"$LG/repos/LGMP/lgmp/src" -c "$src" -o "$obj" &
  OBJS="$OBJS $obj"
done
clang $CFLAGS -fobjc-arc -c "$LG/host/platform/Darwin/capture/SCK/src/sck.m" \
  -o "$OUT/obj/sck.o" &
clang $CFLAGS -fobjc-arc -c "$LG/host/platform/Darwin/src/hidinput.m" \
  -o "$OUT/obj/hidinput.o" &
CXXFLAGS="$(echo "$CFLAGS" | sed 's/-std=gnu11/-std=gnu++17/; s/-ffast-math//')"
CLIP=$LG/host/platform/Darwin/src/clipboard
for f in CLGMPClipboardFiles CLGMPClipboardTransport; do
  clang++ $CXXFLAGS -c "$CLIP/$f.cpp" -o "$OUT/obj/$f.o" &
  OBJS="$OBJS $OUT/obj/$f.o"
done
clang++ $CXXFLAGS -fobjc-arc -c "$CLIP/pasteboard.mm" -o "$OUT/obj/pasteboard.o" &
wait
OBJS="$OBJS $OUT/obj/sck.o $OUT/obj/hidinput.o $OUT/obj/pasteboard.o"

clang++ -arch x86_64 -mmacosx-version-min=14.0 -o "$OUT/looking-glass-host" $OBJS \
  -framework Foundation -framework AppKit -framework ScreenCaptureKit \
  -framework CoreMedia -framework CoreVideo -framework CoreGraphics \
  -framework IOKit -framework IOSurface -framework Metal
clang -arch x86_64 -mmacosx-version-min=14.0 -O2 -fobjc-arc -Wall \
  -o "$OUT/lg-vdisplay" vdisplay/lg-vdisplay.m \
  -framework Foundation -framework CoreGraphics
codesign -f -s - --entitlements \
  "$LG/host/platform/Darwin/looking-glass-host.entitlements" "$OUT/looking-glass-host"
codesign -f -s - "$OUT/lg-vdisplay"
echo "built $OUT/looking-glass-host $OUT/lg-vdisplay"
