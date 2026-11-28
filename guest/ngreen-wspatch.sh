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
    # A WindowServer that restarts after the first one ends the login
    # session, and loginwindow logs in automatically only once per boot
    # (didRunThisBoot): let it log in again.
    if [ -n "$done" ]; then
      /bin/rm -f /var/run/com.apple.loginwindow.didRunThisBoot
      /usr/bin/defaults delete /Library/Preferences/com.apple.loginwindow autoLoginUserScreenLocked 2>/dev/null
      # The new loginwindow has already passed its auto-login check: restart
      # it while nobody is logged in.
      sleep 3
      lw=$(/usr/bin/pgrep -x loginwindow)
      if [ "$(/usr/bin/stat -f %Su /dev/console)" = root ] && [ -n "$lw" ]; then
        /bin/kill -9 $lw
      fi
      echo "WindowServer restarted ($done -> $ws): auto-login re-armed"
    fi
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
