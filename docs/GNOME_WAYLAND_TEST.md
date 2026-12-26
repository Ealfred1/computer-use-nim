# Trying it on a real GNOME computer (Wayland)

For Ubuntu 24.04 or Fedora with GNOME 46 to 49. So far it has only run on a virtual
GNOME 46 screen in CI, so this is its first try on real hardware.

## Build

Install Nim 2.4.4, then the libraries. On Ubuntu:

```sh
sudo apt install pkg-config libx11-dev libxtst-dev libxi-dev libxrandr-dev libpng-dev \
  libturbojpeg0-dev libatspi2.0-dev libpipewire-0.3-dev
nim c -d:release -o:cu-server src/computer_use_mcp.nim
```

The `libs/` folder must be present, as for any build of this project.

## Install the GNOME extension

GNOME does not let a program list windows or listen for your stop keys, so a small
extension does both.

```sh
cp -r src/cu_server/platform/linux/gnome-extension \
  ~/.local/share/gnome-shell/extensions/computer-use@computer-use-nim
```

Log out and back in, then:

```sh
gnome-extensions enable computer-use@computer-use-nim
gsettings set org.gnome.desktop.interface toolkit-accessibility true
```

## Approve screen sharing

The first screenshot or click opens GNOME's "Remote Desktop" dialog. Turn on
"Allow Remote Interaction", choose your screen and press Share. You decide this; the
server never answers it. It remembers the choice if you leave "Remember This Selection" on.

## Your stop keys

| Keys | Effect |
| --- | --- |
| Ctrl+Alt+Shift+Esc | stop everything |
| Ctrl+Alt+Shift+R | allow actions again |
| Shake the mouse | stop everything |

While the extension is enabled, GNOME's own uses of those two shortcuts (cycle panels
backwards, and the screen recording window) are switched off. Disabling the extension
gives them back. Without the extension the server refuses to act.

## What to check

1. Ask the agent to list your windows and take a screenshot.
2. Ask it to type into a text editor and click a button.
3. While it works, press the stop keys. The next action must be refused.
4. Ask it to reset the stop itself. It must stay stopped.
5. Press the reset keys, then ask it to continue.
6. With two monitors, repeat a click on the second one.

## Known limits

- Remapping the stop keys does not work on Wayland.
- The clipboard tools are not supported on Wayland yet.
- Characters such as é or ✓ are pasted. Copied text comes back afterwards, but a copied
  image or file is lost, and terminals do not paste with Ctrl+V.
- The server will not press Ctrl, Alt and Shift together, so that it cannot clear a stop.
- While the extension is enabled, any program in your session can ask it for the window
  list, move or close windows, and paste over the clipboard for a moment. Disable it
  when you are not using the server.
