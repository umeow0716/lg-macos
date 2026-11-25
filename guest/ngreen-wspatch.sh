#!/bin/sh
# Patch each new WindowServer through the debugger (Tahoe refuses code
# changes through Lilu; needs csr-active-config with task_for_pid allowed):
# CoreAnimation's software renderer aborts in CA::OGL::Context::push_surface
# when a flattened layer's surface is already the current target, and
# CoreDisplay keeps IOPresentment (GPU-composited displays) off because no
# framebuffer names a GPU vendor. See ngreen_wspatch.py.
done=
while :; do
  ws=$(/usr/bin/pgrep -x WindowServer)
  if [ -n "$ws" ] && [ "$ws" != "$done" ]; then
    if /usr/bin/lldb -p "$ws" --batch \
        -o "command script import /usr/local/libexec/ngreen_wspatch.py" -o detach 2>&1 |
        grep ngpatch; then
      done=$ws
      # CoreDisplay's display pipes check clears useIOP again during the
      # session start that follows a WindowServer start: set it again later.
      (for d in 15 30 60; do
        sleep $d
        [ "$(/usr/bin/pgrep -x WindowServer)" = "$ws" ] || exit 0
        /usr/bin/lldb -p "$ws" --batch \
          -o "command script import /usr/local/libexec/ngreen_wspatch.py" -o detach 2>&1 | grep "IOPresentment"
      done) &
    fi
  fi
  sleep 1
done
