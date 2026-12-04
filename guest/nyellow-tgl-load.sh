#!/bin/sh
# Start the TGL accelerator once NootedYellow (which patches it on load) is up.
# Remove /etc/nyellow-tgl-autoload to keep the accelerator off at boot.
# Boot with -nynotglauto to skip it once (e.g. from the OpenCore picker).
[ -e /etc/nyellow-tgl-autoload ] || exit 0
/usr/sbin/sysctl -n kern.bootargs | grep -q -- -nynotglauto && exit 0
until /usr/sbin/kextstat -l -b dev.umeow0716.NootedYellow | grep -q NootedYellow; do
  sleep 0.2
done
# The ICL accelerator (-nyicl) is in the System KC: nothing to load.
icl=
/usr/sbin/sysctl -n kern.bootargs | grep -q -- -nyicl && icl=1
if [ -z "$icl" ]; then
# Lilu arms its kext load hook shortly after the plugin itself starts; a load
# before that skips the NootedYellow patches and leaves the accelerator idle.
sleep 5
# Early in boot kernelmanagerd may not take requests yet (and kmutil still
# exits 0), so retry until the accelerator shows up.
loaded=
for i in $(seq 30); do
  /usr/bin/kmutil showloaded --list-only -b com.xxxxx.driver.AppleIntelTGLGraphics 2>/dev/null |
    grep -q AppleIntelTGLGraphics && { loaded=1; break; }
  /usr/bin/kmutil load --load-style start-only -b com.xxxxx.driver.AppleIntelTGLGraphics
  sleep 3
done
[ -n "$loaded" ] || exit 1
fi

# WindowServer picks its compositor once, at its start, and it starts before
# the accelerator: restart it so it composites with Metal. loginwindow only
# auto-logs in on its first run after boot, which it remembers in
# didRunThisBoot; drop that so the restarted loginwindow logs in again. It
# also locks the screen if the killed session had its shield up at the time.
/usr/sbin/sysctl -n kern.bootargs | grep -q -- -nynowsrestart && exit 0
# ICL starts before WindowServer, which then picks Metal by itself.
[ -n "$icl" ] && exit 0
until /usr/sbin/ioreg -r -c IntelAccelerator -d 1 | grep -q IntelAccelerator; do sleep 1; done
sleep 2
rm -f /var/run/com.apple.loginwindow.didRunThisBoot
/usr/bin/defaults delete /Library/Preferences/com.apple.loginwindow autoLoginUserScreenLocked 2>/dev/null
/usr/bin/killall -9 WindowServer
echo "restarted WindowServer for the Metal compositor"
