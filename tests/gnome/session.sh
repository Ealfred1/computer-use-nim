#!/bin/bash
# Boot a headless GNOME Wayland session and run "$@" inside it. For throwaway machines (CI).
set -u
here=$(cd "$(dirname "$0")" && pwd)
export XDG_RUNTIME_DIR=$(mktemp -d) XDG_CURRENT_DESKTOP=GNOME XDG_SESSION_TYPE=wayland LIBGL_ALWAYS_SOFTWARE=1
mkdir -p ~/.local/share/gnome-shell/extensions
cp -r "$here/../../src/cu_server/platform/linux/gnome-extension" \
      ~/.local/share/gnome-shell/extensions/computer-use@computer-use-nim
exec dbus-run-session -- bash -c '
  gsettings set org.gnome.desktop.interface toolkit-accessibility true
  gsettings set org.gnome.shell enabled-extensions "[\"computer-use@computer-use-nim\"]"
  pipewire >/tmp/pipewire.log 2>&1 &
  wireplumber >/tmp/wireplumber.log 2>&1 &
  MUTTER_DEBUG=screen-cast,remote-desktop gnome-shell --headless --wayland --virtual-monitor 1280x800 >/tmp/shell.log 2>&1 &
  for _ in $(seq 60); do [ -S "$XDG_RUNTIME_DIR/wayland-0" ] && break; sleep 0.5; done
  export WAYLAND_DISPLAY=wayland-0
  dbus-update-activation-environment WAYLAND_DISPLAY XDG_CURRENT_DESKTOP XDG_SESSION_TYPE
  sleep 5
  /usr/libexec/xdg-desktop-portal-gnome >/tmp/portal-gnome.log 2>&1 &
  sleep 2
  /usr/libexec/xdg-desktop-portal >/tmp/portal.log 2>&1 &
  sleep 3
  "$@"
  status=$?
  echo "== extension errors"; grep -n -A6 -iE "JS ERROR|computer-use" /tmp/shell.log | head -30
  echo "== shell log"; grep -iE "error|warning|computer" /tmp/shell.log | head -30
  echo "== portal logs"; head -20 /tmp/portal.log /tmp/portal-gnome.log
  echo "== pw logs"; head -30 /tmp/pipewire.log /tmp/wireplumber.log
  echo "== shell tail"; grep -iE "screen.?cast|pipewire|remote|stream" /tmp/shell.log | head -20
  kill $(jobs -p) 2>/dev/null
  exit $status
' session "$@"
