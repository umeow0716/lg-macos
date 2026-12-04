#!/bin/sh
# Patch each new WindowServer through the debugger (Tahoe refuses code
# changes through Lilu; needs csr-active-config with task_for_pid allowed):
# CoreAnimation's software renderer aborts in CA::OGL::Context::push_surface
# when a flattened layer's surface is already the current target, and
# CoreDisplay keeps IOPresentment (GPU-composited displays) off unless the
# kernel provides a display pipe for the display. See nyellow_wspatch.py.
#
# NootedYellow's ICL path needs none of it: its kernel display pipe and
# framebuffer vendor name keep IOPresentment on, so WindowServer composites
# with Metal from the start and never reaches the software renderer's
# asserts. It reports that as debug.ngiop = 3, set before WindowServer starts.
# (The TGL accelerator loads after WindowServer starts: patch there.)
/usr/sbin/sysctl -n kern.bootargs | grep -q -- -nyicl &&
for i in $(seq 30); do
  if [ "$(/usr/sbin/sysctl -n debug.ngiop 2>/dev/null)" = 3 ]; then
    echo "kernel display pipe present: nothing to patch"
    exit 0
  fi
  sleep 1
done
done=
killed=0
while :; do
  ws=$(/usr/bin/pgrep -x WindowServer)
  if [ -n "$ws" ] && [ "$ws" != "$done" ]; then
    # Patch first: the asserts fire within seconds of the first frames.
    if /usr/bin/lldb -p "$ws" --batch \
        -o "command script import /usr/local/libexec/nyellow_wspatch.py" -o detach 2>&1 |
        grep nypatch; then
      prev=$done
      done=$ws
      # A WindowServer that restarts after the first one ends the login
      # session, and loginwindow logs in automatically only once per boot
      # (didRunThisBoot): let it log in again.
      if [ -n "$prev" ]; then
        /bin/rm -f /var/run/com.apple.loginwindow.didRunThisBoot
        /usr/bin/defaults delete /Library/Preferences/com.apple.loginwindow autoLoginUserScreenLocked 2>/dev/null
        # The new loginwindow has already passed its auto-login check:
        # restart it while nobody is logged in. That restarts WindowServer
        # too, so at most once a minute, or a session that cannot come up
        # turns into a restart loop.
        sleep 3
        lw=$(/usr/bin/pgrep -x loginwindow)
        now=$(/bin/date +%s)
        if [ "$(/usr/bin/stat -f %Su /dev/console)" = root ] && [ -n "$lw" ] &&
            [ $((now - killed)) -ge 60 ]; then
          /bin/kill -9 $lw
          killed=$now
        fi
        echo "WindowServer restarted ($prev -> $ws): auto-login re-armed"
      fi
      # CoreDisplay's display pipes check clears useIOP again during the
      # session start that follows a WindowServer start: set it again later.
      (for d in 15 30 60; do
        sleep $d
        [ "$(/usr/bin/pgrep -x WindowServer)" = "$ws" ] || exit 0
        /usr/bin/lldb -p "$ws" --batch \
          -o "command script import /usr/local/libexec/nyellow_wspatch.py" -o detach 2>&1 | grep "IOPresentment on"
      done) &
    fi
  fi
  sleep 1
done
