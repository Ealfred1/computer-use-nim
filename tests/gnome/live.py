#!/usr/bin/env python3
"""The real server in a GNOME Wayland session: looking works, acting is refused. usage: live.py <server>"""
import json, os, re, subprocess, sys, time
import gi
gi.require_version("Atspi", "2.0")
from gi.repository import Atspi, Gio, GLib

here = os.path.dirname(os.path.abspath(__file__))
failures, passed = [], 0


def check(name, ok, detail=""):
    global passed
    if ok:
        passed += 1
        print("  ok  ", name)
    else:
        failures.append(name)
        print("  FAIL", name, str(detail)[:1200])


server = subprocess.Popen([sys.argv[1], "--no-audit-log"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
n = 0


def rpc(method, params):
    global n
    n += 1
    server.stdin.write(json.dumps({"jsonrpc": "2.0", "id": n, "method": method, "params": params}) + "\n")
    server.stdin.flush()
    line = server.stdout.readline()
    if not line:
        raise SystemExit(f"server exited during {method} {params}: {server.poll()}")
    return json.loads(line)


def call(tool, **args):
    r = rpc("tools/call", {"name": tool, "arguments": args})
    if "error" in r:
        return False, r["error"]["message"]
    text = "".join(c.get("text", "") for c in r["result"].get("content", []))
    try:
        return not r["result"].get("isError"), json.loads(text)
    except ValueError:
        return not r["result"].get("isError"), text


def windows():
    ok, data = call("list_windows", filter="CU Wayland Test")
    return data if isinstance(data, list) else data.get("windows", []) if isinstance(data, dict) else []


def shell(method, args=None):
    bus = Gio.bus_get_sync(Gio.BusType.SESSION)
    return bus.call_sync("org.gnome.Shell", "/org/computeruse/Windows", "org.computeruse.Windows", method, args, None,
                         Gio.DBusCallFlags.NONE, 5000, None).unpack()


def button_extents():
    def search(node, depth=0):
        if node is None or depth > 12:
            return None
        if node.get_name() == "Press me" and node.get_role_name() in ("push button", "button"):
            return node.get_component_iface().get_extents(Atspi.CoordType.WINDOW)
        for i in range(node.get_child_count()):
            found = search(node.get_child_at_index(i), depth + 1)
            if found:
                return found

    return search(Atspi.get_desktop(0))


rpc("initialize", {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "gnome", "version": "1"}})
app = subprocess.Popen([sys.executable, os.path.join(here, "testapp.py")])
try:
    time.sleep(5)
    print("looking")
    ok, data = call("get_status")
    check("status", ok, data)
    ok, data = call("list_monitors")
    check("lists the monitor", ok and "1280" in json.dumps(data), data)
    rows = windows()
    check("lists the window", len(rows) == 1, rows)
    ok, data = call("get_cursor_pos")
    check("reads the pointer position", ok and "x" in json.dumps(data), data)
    hwnd, rect = rows[0]["hwnd"], rows[0]["rect"]
    ok, data = call("uia_snapshot", hwnd=hwnd, verbose=True)
    tree = data if isinstance(data, str) else data.get("tree", json.dumps(data))
    print(tree)
    check("reads the controls", ok and 'button "Press me"' in tree and "hello wayland" in tree, data)
    check("never shows the password", "hunter2" not in tree)
    line = next((l for l in tree.splitlines() if 'button "Press me"' in l), "")
    ref = int(re.search(r"\[(\d+)\]", line).group(1)) if line else 0
    # The snapshot prints no positions, so check the server's method itself: the app's
    # window-relative position plus the origin the extension reports must land inside the
    # window, with this button on the frame's bottom edge.
    button, origin = button_extents(), shell("Info", GLib.Variant("(t)", (hwnd,)))[1:]
    top, left = button.y + origin[1], button.x + origin[0]
    print("       window", rect, "origin", origin, "button in window", (button.x, button.y, button.width, button.height))
    check("element positions match the screen",
          abs(left - rect["left"]) <= 2 and abs(top + button.height - rect["bottom"]) <= 2,
          (left, top + button.height, rect))

    print("acting is refused")
    for name, tool, args in [
            ("moving a window", "move_window", {"hwnd": hwnd, "x": 10, "y": 10, "width": 300, "height": 200}),
            ("pressing keys", "press_key", {"key": "a"}), ("clicking", "click", {"x": 100, "y": 100}),
            ("pressing a button", "uia_invoke", {"ref": ref}), ("screenshots", "screenshot", {}),
            ("the clipboard", "clipboard_get", {})]:
        ok, data = call(tool, **args)
        check(f"refuses {name} with a reason", not ok and len(str(data)) > 30, data)
    check("the window did not move", windows()[0]["rect"] == rect, windows())
finally:
    app.kill()
    server.stdin.close()
print(f"\n{passed} passed, {len(failures)} failed")
sys.exit(1 if failures else 0)
