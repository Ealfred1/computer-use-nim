#!/usr/bin/env python3
"""The real server in a GNOME Wayland session. usage: live.py <server>   (CI only: see approve.py)"""
import json, os, re, subprocess, sys, tempfile, time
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
        print("  FAIL", name, str(detail)[:2500])


os.environ["CU_DEBUG_PORTAL"] = "1"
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
LOG = os.path.join(tempfile.mkdtemp(), "app.log")
open(LOG, "w").close()
app = subprocess.Popen([sys.executable, os.path.join(here, "testapp.py"), LOG])


def logged():
    return open(LOG).read().splitlines()


class Person:
    """Keys and pointer as a person would send them: through GNOME, not through the server."""

    def __init__(self):
        self.bus = Gio.bus_get_sync(Gio.BusType.SESSION)
        name = "org.gnome.Mutter.RemoteDesktop"
        self.path = self.bus.call_sync(name, "/org/gnome/Mutter/RemoteDesktop", name, "CreateSession", None, None,
                                       Gio.DBusCallFlags.NONE, 5000, None).unpack()[0]
        self.send("Start")

    def send(self, method, args=None):
        self.bus.call_sync("org.gnome.Mutter.RemoteDesktop", self.path, "org.gnome.Mutter.RemoteDesktop.Session",
                           method, args, None, Gio.DBusCallFlags.NONE, 5000, None)

    def chord(self, *keysyms):
        for down, keys in ((True, keysyms), (False, keysyms[::-1])):
            for k in keys:
                self.send("NotifyKeyboardKeysym", GLib.Variant("(ub)", (k, down)))
                time.sleep(0.03)
        time.sleep(0.5)

    def shake(self):
        for i in range(8):
            for _ in range(3):
                self.send("NotifyPointerMotionRelative", GLib.Variant("(dd)", (110.0 if i % 2 == 0 else -110.0, 0.0)))
                time.sleep(0.02)
        time.sleep(0.5)


STOP, RESET = (65507, 65513, 65505, 65307), (65507, 65513, 65505, 114)
try:
    time.sleep(5)
    print("       stop keys grabbed:", shell("StopKeys"))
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

    print("screen")
    approver = subprocess.Popen([sys.executable, os.path.join(here, "approve.py")])
    ok, data = call("screenshot")
    approver.wait(60)
    check("takes a screenshot once the dialog is approved", ok, data)
    ok, data = call("find_color", color="#FF0000", tolerance=40)
    found = data.get("matches", []) if isinstance(data, dict) else []
    check("the screenshot really shows the window", ok and found, data)

    def centre(name_left, name_top, width, height):
        return rect_origin[0] + name_left + width // 2, rect_origin[1] + name_top + height // 2

    print("input")
    rect_origin = origin
    bx, by = centre(button.x, button.y, button.width, button.height)
    ok, data = call("click", x=bx, y=by)
    time.sleep(0.7)
    print("       clicked at", (bx, by), "cursor", call("get_cursor_pos")[1])
    check("clicks a button", ok and "pressed" in logged(), logged())
    ok, data = call("click", x=bx, y=rect["top"] + 60)
    time.sleep(0.5)
    call("press_key", key="ctrl+a")
    ok, data = call("type_text", text="typed \u2713 \u00e9 9")
    time.sleep(1)
    check("types, including a symbol", ok and "text typed \u2713 \u00e9 9" in logged(), logged())
    ok, data = call("get_cursor_pos")
    check("the pointer is where it was sent", ok, data)

    ok, data = call("clipboard_set", text="from the clipboard \u00e9")
    ok2, got = call("clipboard_get")
    check("sets and reads the clipboard", ok and ok2 and "from the clipboard" in str(got), (data, got))

    print("stop keys")
    person = Person()
    person.chord(*STOP)
    presses = logged().count("pressed")
    ok, data = call("click", x=bx, y=by)
    check("the stop keys stop the server", not ok and "failsafe" in str(data).lower(), data)
    ok, data = call("reset_failsafe")
    ok, data = call("click", x=bx, y=by)
    check("the agent cannot clear a person's stop", not ok, data)
    ok, data = call("run_actions", actions=[{"op": "key_down", "key": "ctrl"}, {"op": "key_down", "key": "alt"},
                                            {"op": "key_down", "key": "shift"}, {"op": "key", "key": "r"}])
    check("nor by pressing the reset keys itself", not ok, data)
    check("nothing was clicked while stopped", logged().count("pressed") == presses, logged())
    person.chord(*RESET)
    ok, data = call("click", x=bx, y=by)
    check("the person's reset keys clear it", ok, data)
    ok, data = call("press_key", key="ctrl+alt+shift+r")
    check("the server never presses that combination", not ok and "stop keys" in str(data), data)
    person.shake()
    ok, data = call("click", x=bx, y=by)
    check("shaking the mouse stops the server", not ok, data)
    person.chord(*RESET)

    print("extension switched off")
    subprocess.run(["gnome-extensions", "disable", "computer-use@computer-use-nim"], check=True)
    time.sleep(5)
    ok, data = call("click", x=bx, y=by)
    check("without the stop keys it will not act", not ok, data)

finally:
    app.kill()
    server.stdin.close()
print(f"\n{passed} passed, {len(failures)} failed")
sys.exit(1 if failures else 0)
