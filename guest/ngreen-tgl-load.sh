#!/bin/sh
# Start the TGL accelerator once NootedGreen (which patches it on load) is up.
# Remove /etc/ngreen-tgl-autoload to keep the accelerator off at boot.
# Boot with -ngnotglauto to skip it once (e.g. from the OpenCore picker).
[ -e /etc/ngreen-tgl-autoload ] || exit 0
/usr/sbin/sysctl -n kern.bootargs | grep -q -- -ngnotglauto && exit 0
until /usr/sbin/kextstat -l -b com.StezzaPilot.NootedGreen | grep -q NootedGreen; do
  sleep 0.2
done
# Lilu arms its kext load hook shortly after the plugin itself starts; a load
# before that skips the NootedGreen patches and leaves the accelerator idle.
sleep 5
# Early in boot kernelmanagerd may not take requests yet (and kmutil still
# exits 0), so retry until the accelerator shows up.
for i in $(seq 30); do
  /usr/bin/kmutil load --load-style start-only -b com.xxxxx.driver.AppleIntelTGLGraphics
  /usr/bin/kmutil showloaded --list-only -b com.xxxxx.driver.AppleIntelTGLGraphics 2>/dev/null |
    grep -q AppleIntelTGLGraphics && exit 0
  sleep 3
done
exit 1
