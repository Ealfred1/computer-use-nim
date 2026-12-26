#!/bin/sh
# Run the live desktop test as root on a disposable Linux machine or VM.
# usage: sudo tests/linux/run.sh /path/to/computer_use_mcp
# needs: libpipewire, xorg-server + dummy video + libinput drivers, udev, openbox, at-spi2-core,
#        dbus, xclip, xwininfo, xprop, python3 with gobject (Gtk 3) and evdev.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
server=$1
modprobe uinput
pgrep udevd >/dev/null || udevd --daemon
udevadm trigger && udevadm settle
export DISPLAY=:99 XDG_SESSION_TYPE=x11
if xprop -root >/dev/null 2>&1; then
  echo "A screen is already running on $DISPLAY (left over from an earlier run?). Stop it first." >&2
  exit 1
fi
Xorg :99 -config "$here/xorg.conf" -noreset -nolisten tcp >/tmp/cu-xorg.log 2>&1 &
xorg=$!
trap 'kill $xorg 2>/dev/null; wait $xorg 2>/dev/null || true' EXIT
trap 'exit 1' INT TERM
for _ in $(seq 50); do xprop -root >/dev/null 2>&1 && break; sleep 0.2; done
dbus-run-session -- sh -c 'openbox >/tmp/cu-openbox.log 2>&1 & sleep 1; python3 -u "$0" "$1"' "$here/live.py" "$server"
