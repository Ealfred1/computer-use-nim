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
  sleep 2
  MUTTER_DEBUG=screen-cast,remote-desktop PIPEWIRE_DEBUG=2 G_MESSAGES_DEBUG=all gnome-shell --headless --wayland --virtual-monitor 1280x800 >/tmp/shell.log 2>&1 &
  for _ in $(seq 60); do [ -S "$XDG_RUNTIME_DIR/wayland-0" ] && break; sleep 0.5; done
  export WAYLAND_DISPLAY=wayland-0
  dbus-update-activation-environment WAYLAND_DISPLAY XDG_CURRENT_DESKTOP XDG_SESSION_TYPE
  sleep 5
  G_MESSAGES_DEBUG=all /usr/libexec/xdg-desktop-portal-gnome >/tmp/portal-gnome.log 2>&1 &
  sleep 2
  G_MESSAGES_DEBUG=all /usr/libexec/xdg-desktop-portal >/tmp/portal.log 2>&1 &
  sleep 3
  dbus-monitor "interface=org.freedesktop.impl.portal.RemoteDesktop" "interface=org.freedesktop.impl.portal.ScreenCast" \
    "interface=org.gnome.Mutter.ScreenCast" "interface=org.gnome.Mutter.ScreenCast.Session" \
    "interface=org.gnome.Mutter.ScreenCast.Stream" "interface=org.gnome.Mutter.RemoteDesktop.Session,member=Start" \
    "type=error" >/tmp/bus.log 2>&1 &
  "$@"
  status=$?
  echo "== extension errors"; grep -n -A6 -iE "JS ERROR|computer-use" /tmp/shell.log | head -30
  echo "== shell log"; grep -iE "error|warning|computer" /tmp/shell.log | head -30
  echo "== portal logs"; grep -ihE "screen.?cast|remote.?desktop|pipewire|stream|session|start|response|fail|critical" /tmp/portal.log /tmp/portal-gnome.log | tail -60
  echo "== pw logs"; head -30 /tmp/pipewire.log /tmp/wireplumber.log
  echo "== shell tail"; grep -iE "screen.?cast|pipewire|remote.?desktop|stream|critical|JS ERROR" /tmp/shell.log | tail -40
  grep -E "pw\.|SCREEN_CAST|REMOTE|MetaScreenCast|screen-cast" /tmp/shell.log | tail -40
  echo "== bus"; grep -E "^(method call|method return|error|signal)|string \"|object path|uint32" /tmp/bus.log | grep -B2 -A6 -iE "screencast|ScreenCast|impl.portal|error" | cut -c1-200 | head -150
  kill $(jobs -p) 2>/dev/null
  exit $status
' session "$@"
