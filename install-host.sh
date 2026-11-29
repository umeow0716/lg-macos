#!/bin/sh
# Install looking-glass-host (and, with LG_VDISPLAY=1, lg-vdisplay) as per-login LaunchAgents with
# screen recording permission (run as root).
set -eu
cd "$(dirname "$0")"
bin=/usr/local/bin/looking-glass-host
vdisplay=/usr/local/bin/lg-vdisplay
tcc="/Library/Application Support/com.apple.TCC/TCC.db"

mkdir -p /usr/local/bin
install -m 755 -o root -g wheel build/host/looking-glass-host "$bin"
install -m 755 -o root -g wheel build/host/lg-vdisplay "$vdisplay"

# TCC pins the code signature; the ad-hoc requirement is the binary's cdhash.
codesign -d -r- "$bin" 2>&1 | sed -n 's/^.*designated => //p' > /tmp/lg-req.txt
csreq -r /tmp/lg-req.txt -b /tmp/lg-req.bin
req=$(xxd -p /tmp/lg-req.bin | tr -d '\n')
rm -f /tmp/lg-req.txt /tmp/lg-req.bin
sqlite3 "$tcc" "INSERT OR REPLACE INTO access
  (service, client, client_type, auth_value, auth_reason, auth_version, csreq, flags)
  VALUES ('kTCCServiceScreenCapture', '$bin', 1, 2, 4, 1, X'$req', 0);"
killall tccd 2>/dev/null || true

writeAgent()
{
  label=$1
  shift
  args=""
  for arg in "$@"; do
    args="$args		<string>$arg</string>
"
  done
  cat > "/Library/LaunchAgents/$label.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>$label</string>
	<key>ProgramArguments</key>
	<array>
$args	</array>
	<key>LimitLoadToSessionType</key>
	<string>Aqua</string>
	<key>RunAtLoad</key>
	<true/>
	<key>KeepAlive</key>
	<true/>
	<key>ThrottleInterval</key>
	<integer>5</integer>
	<key>ProcessType</key>
	<string>Interactive</string>
	<key>StandardOutPath</key>
	<string>/tmp/$label.log</string>
	<key>StandardErrorPath</key>
	<string>/tmp/$label.log</string>
</dict>
</plist>
PLIST
  chown root:wheel "/Library/LaunchAgents/$label.plist"
  chmod 644 "/Library/LaunchAgents/$label.plist"
}

# The host captures the main display by default: the pointer (QEMU's absolute
# tablet) lives there, so on a secondary virtual display the client shows no
# cursor and input lands on a screen it does not show. LG_VDISPLAY=1 restores
# the separate virtual display. Its plist is only removed here, never booted
# out: removing a display under the CPU compositor crashes WindowServer.
if [ "${LG_VDISPLAY:-0}" = 1 ]; then
  writeAgent io.looking-glass.vdisplay "$vdisplay" 1920 1080 144
else
  rm -f /Library/LaunchAgents/io.looking-glass.vdisplay.plist
fi
writeAgent io.looking-glass.host "$bin"

# (re)start the host in the logged-in user's session, if any. The virtual
# display is only started when missing: removing a display under the CPU
# compositor crashes WindowServer.
user=$(stat -f %Su /dev/console)
if [ "$user" != root ]; then
  uid=$(id -u "$user")
  [ "${LG_VDISPLAY:-0}" = 1 ] && ! launchctl print "gui/$uid/io.looking-glass.vdisplay" >/dev/null 2>&1 &&
    launchctl bootstrap "gui/$uid" /Library/LaunchAgents/io.looking-glass.vdisplay.plist
  launchctl bootout "gui/$uid/io.looking-glass.host" 2>/dev/null || true
  # bootout returns before the old instance is gone (bootstrap then fails with 5)
  for _ in 1 2 3 4 5; do
    launchctl bootstrap "gui/$uid" /Library/LaunchAgents/io.looking-glass.host.plist 2>/dev/null && break
    sleep 1
  done
fi
echo installed
