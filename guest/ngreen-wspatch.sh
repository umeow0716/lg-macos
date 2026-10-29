#!/bin/sh
# Every display in this VM is composited by CoreAnimation's software
# renderer, which aborts WindowServer in CA::OGL::Context::push_surface when
# a flattened layer's surface is already the current target (nested
# flattening; ScreenCaptureKit capture and display changes hit it). Tahoe
# refuses code changes through Lilu, so patch each new WindowServer through
# the debugger (needs csr-active-config with task_for_pid allowed).
addr=$(/usr/bin/python3 -c '
import ctypes
libc = ctypes.CDLL(None); start = ctypes.c_uint64()
libc.syscall(294, ctypes.byref(start))   # shared_region_check_np
print(hex(0x7ff80d1f81bd - 0x7ff800000000 + start.value))  # push_surface+0x35, 25G229
')
done=
while :; do
  ws=$(/usr/bin/pgrep -x WindowServer)
  if [ -n "$ws" ] && [ "$ws" != "$done" ]; then
    if NG_ADDR=$addr /usr/bin/lldb -p "$ws" --batch \
        -o "command script import /usr/local/libexec/ngreen_wspatch.py" -o detach 2>&1 |
        grep ngpatch; then
      done=$ws
    fi
  fi
  sleep 1
done
