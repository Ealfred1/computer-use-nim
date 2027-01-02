#!/usr/bin/env python3
"""Drive the real server against a real X11 desktop and check what actually happened.

Run through run.sh, which provides the X server, window manager and accessibility bus.
"""
import base64, json, os, subprocess, sys, time

SERVER = sys.argv[1]
HERE = os.path.dirname(os.path.abspath(__file__))
APP_LOG = "/tmp/cu-app.log"
failures, passed = [], 0


def check(name, ok, detail=""):
    global passed
    if ok:
        passed += 1
        print("  ok  ", name)
    else:
        failures.append(name)
        print("  FAIL", name, str(detail)[:700])


class Server:
    def __init__(self, *flags):
        self.p = subprocess.Popen([SERVER, "--no-audit-log", *flags], stdin=subprocess.PIPE,
                                  stdout=subprocess.PIPE, stderr=open("/tmp/cu-server.log", "a"), text=True)
        self.n = 0
        self.rpc("initialize", {"protocolVersion": "2025-06-18", "capabilities": {},
                                "clientInfo": {"name": "live", "version": "1"}})

    def rpc(self, method, params):
        self.n += 1
        self.p.stdin.write(json.dumps({"jsonrpc": "2.0", "id": self.n, "method": method, "params": params}) + "\n")
        self.p.stdin.flush()
        line = self.p.stdout.readline()
        if not line:
            raise SystemExit(f"server exited during {method} {params}: code {self.p.poll()}")
        return json.loads(line)

    def call(self, tool, **args):
        """Returns (ok, parsed text or raw string, image bytes or None)."""
        r = self.rpc("tools/call", {"name": tool, "arguments": args})
        if "error" in r:
            return False, r["error"]["message"], None
        res = r["result"]
        text, image = "", None
        for c in res.get("content", []):
            if c["type"] == "text":
                text += c["text"]
            else:
                image = base64.b64decode(c["data"])
        try:
            data = json.loads(text)
        except ValueError:
            data = text
        return not res.get("isError"), data, image

    def close(self):
        self.p.stdin.close()
        try:
            self.p.wait(5)
            return True
        except subprocess.TimeoutExpired:
            self.p.kill()
            return False


def events(kind=None):
    with open(APP_LOG) as f:
        out = [json.loads(line) for line in f if line.strip()]
    return [e for e in out if kind is None or e["e"] == kind]


def clear():
    open(APP_LOG, "w").close()


def settle(t=0.4):
    time.sleep(t)


def find_line(tree, *needles):
    for line in tree.splitlines():
        if all(n in line for n in needles):
            return int(line.split("[", 1)[1].split("]", 1)[0])
    return None


clear()
s = Server()
tools = s.rpc("tools/list", {})["result"]["tools"]
check("lists all 93 tools", len(tools) == 93, len(tools))

print("screen")
ok, st, _ = s.call("get_screen_state", include_monitors=True)
check("screen state", ok and "1280" in json.dumps(st), st)
ok, mon, _ = s.call("list_monitors")
check("monitors", ok and "1280" in json.dumps(mon), mon)
for fmt, magic in (("png", b"\x89PNG"), ("jpeg", b"\xff\xd8\xff")):
    ok, data, img = s.call("screenshot", format=fmt)
    check(f"screenshot as {fmt}", ok and img is not None and img.startswith(magic), data)
    if img and fmt == "png":
        open("/tmp/cu-shot.png", "wb").write(img)

print("launch and windows")
# A path with a space, quoted, must arrive as one argument.
APP_LOG_SPACED = "/tmp/cu app.log"
if os.path.lexists(APP_LOG_SPACED):
    os.remove(APP_LOG_SPACED)
os.symlink(APP_LOG, APP_LOG_SPACED)
ok, data, _ = s.call("launch_app", target="python3", args=f'{HERE}/testapp.py "{APP_LOG_SPACED}"')
check("launch_app", ok, data)
ok, data, _ = s.call("wait_for_window", title="CU Test App", timeout_ms=15000)
check("wait_for_window", ok and "CU Test App" in json.dumps(data), data)
settle(1.5)
ok, wins, _ = s.call("list_windows", filter="CU Test")
text = json.dumps(wins)
check("list_windows finds it", ok and "CU Test App" in text, wins)
rows = wins if isinstance(wins, list) else wins.get("windows", [])
hwnd = rows[0]["hwnd"] if rows else 0
if not hwnd:
    sys.exit("the test window never appeared, so nothing else can be checked")
ok, data, _ = s.call("move_window", hwnd=hwnd, x=100, y=80, width=560, height=480, focus=True)
check("move_window", ok, data)
settle(1)
ok, act, _ = s.call("get_active_window")
check("active window is the app", ok and "CU Test App" in json.dumps(act), act)
info = subprocess.run(["xwininfo", "-id", str(hwnd)], capture_output=True, text=True).stdout
check("window really moved", "Absolute upper-left X:  1" in info, info)

_, _, img = s.call("screenshot", format="png")
open("/tmp/cu-shot.png", "wb").write(img or b"")
print("seeing and clicking: coordinates must round-trip")
clear()
ok, found, _ = s.call("find_color", color="#ff0000", tolerance=10, max_matches=1, stride=2)
m = (found.get("matches") or [None])[0] if isinstance(found, dict) else None
check("find_color sees the red square", ok and m is not None, found)
if m:
    x, y = m.get("x", m.get("cx")), m.get("y", m.get("cy"))
    ok, data, _ = s.call("click", x=x, y=y)
    settle()
    d = events("down")
    check("click lands where the colour was seen", ok and d and abs(d[0]["x"] - x) <= 1 and abs(d[0]["y"] - y) <= 1,
          (x, y, d, data))
    ok, px, _ = s.call("sample_pixels", points=[[x, y]])
    check("sample_pixels reads red", ok and ("255" in json.dumps(px) or "ff0000" in json.dumps(px).lower()), px)
    clear()
    s.call("click", x=x, y=y, double_click=True)
    settle()
    check("double click", any(e["clicks"] == 2 for e in events("down")), events())
    clear()
    s.call("click", x=x, y=y, button="right")
    settle()
    check("right click", any(e["button"] == 3 for e in events("down")), events())
    clear()
    ok, data, _ = s.call("drag", x1=x, y1=y, x2=x + 120, y2=y + 60, duration_ms=200)
    settle()
    up = events("up")
    check("drag presses, moves and releases", ok and len(events("motion")) > 3 and up and abs(up[-1]["x"] - (x + 120)) <= 1
          and abs(up[-1]["y"] - (y + 60)) <= 1, (data, up, len(events("motion"))))
    clear()
    ok, data, _ = s.call("scroll", x=x, y=y, delta_y=-3)
    s.call("scroll", x=x, y=y, delta_y=2)
    settle()
    dirs = [e["dir"] for e in events("scroll")]
    check("scroll up and down", ok and "up" in dirs and "down" in dirs, dirs)
    clear()
    ok, data, _ = s.call("draw_path", strokes=[f"M {x} {y} L {x+100} {y} L {x+100} {y+50}"], speed_px_per_sec=600)
    settle()
    check("draw_path", ok and len(events("motion")) > 3, (data, events()[:5]))

print("accessibility")
ok, tree, _ = s.call("uia_snapshot", hwnd=hwnd)
tree = tree if isinstance(tree, str) else tree.get("tree", json.dumps(tree))
check("uia_snapshot shows the controls", ok and "Press me" in tree and "Agree" in tree, tree)
check("password is never shown", "hunter2" not in tree, tree)
check("working controls are not called disabled",
      not any("[disabled]" in l for l in tree.splitlines() if "Press me" in l or "Agree" in l), tree)
button, agree, message = find_line(tree, "Press me"), find_line(tree, "Agree"), find_line(tree, "Message")
check("controls have refs", None not in (button, agree, message), tree)
if None not in (button, agree, message):
    clear()
    ok, data, _ = s.call("uia_invoke", ref=button)
    settle()
    check("uia_invoke presses the button", ok and events("pressed"), data)
    clear()
    ok, data, _ = s.call("uia_toggle", ref=agree)
    settle()
    check("uia_toggle ticks the box", ok and events("toggled") and events("toggled")[-1]["v"] is True, data)
    clear()
    ok, data, _ = s.call("uia_set_value", ref=message, value="set by ref ✓")
    settle()
    check("uia_set_value", ok and events("text") and events("text")[-1]["v"] == "set by ref ✓", (data, events()))
    ok, data, _ = s.call("uia_read_text", ref=message)
    check("uia_read_text", ok and "set by ref" in json.dumps(data, ensure_ascii=False), data)
    clear()
    ok, data, _ = s.call("uia_click_ref", ref=button)
    settle()
    check("uia_click_ref clicks the real button", ok and events("pressed"), data)

print("keyboard and clipboard")
if message is not None:
    s.call("uia_click_ref", ref=message)
    s.call("press_key", key="ctrl+a")
    s.call("press_key", key="delete")
    typed = "Hello, World! Ünïcode €✓ 世界 {}<>"
    clear()
    ok, data, _ = s.call("type_text", text=typed)
    settle(1)
    got = events("text")[-1]["v"] if events("text") else ""
    check("type_text including unicode", ok and got == typed, (got, data))
    s.call("press_key", key="ctrl+a")
    ok, data, _ = s.call("press_key", key="ctrl+c")
    settle()
    ok, clip, _ = s.call("clipboard_get")
    check("copy with shortcut, read clipboard", ok and typed in json.dumps(clip, ensure_ascii=False), clip)
    ok, data, _ = s.call("clipboard_set", text="pasted ✓ text")
    s.call("press_key", key="ctrl+a")
    s.call("press_key", key="ctrl+v")
    settle()
    got = events("text")[-1]["v"] if events("text") else ""
    check("clipboard_set then paste", ok and got == "pasted ✓ text", (got, data))

print("window control")
ok, data, _ = s.call("window_control", hwnd=hwnd, action="minimize")
settle(1)
state = subprocess.run(["xprop", "-id", str(hwnd), "_NET_WM_STATE"], capture_output=True, text=True).stdout
check("minimize", ok and "HIDDEN" in state, (data, state))
ok, data, _ = s.call("window_control", hwnd=hwnd, action="restore")
settle(1)
state = subprocess.run(["xprop", "-id", str(hwnd), "_NET_WM_STATE"], capture_output=True, text=True).stdout
check("restore", ok and "HIDDEN" not in state, (data, state))

print("a person taking over (virtual hardware device)")
import evdev
from evdev import ecodes as e
ui = evdev.UInput({e.EV_KEY: [e.KEY_LEFTCTRL, e.KEY_LEFTALT, e.KEY_LEFTSHIFT, e.KEY_ESC, e.KEY_R, e.BTN_LEFT],
                   e.EV_REL: [e.REL_X, e.REL_Y]}, name="cu-test-person")
settle(1.5)


def chord(*keys):
    for k in keys:
        ui.write(e.EV_KEY, k, 1)
        ui.syn()
        time.sleep(0.03)
    for k in reversed(keys):
        ui.write(e.EV_KEY, k, 0)
        ui.syn()
        time.sleep(0.03)
    settle()


ok, data, _ = s.call("click", x=5, y=300)
check("the server's own input never trips the stop", ok, data)
chord(e.KEY_LEFTCTRL, e.KEY_LEFTALT, e.KEY_LEFTSHIFT, e.KEY_ESC)
ok, data, _ = s.call("click", x=200, y=200)
check("stop hotkey blocks input", not ok and "hotkey" in str(data).lower(), data)
ok, data, _ = s.call("reset_failsafe")
check("agent cannot clear a person's stop", not ok, data)
chord(e.KEY_LEFTCTRL, e.KEY_LEFTALT, e.KEY_LEFTSHIFT, e.KEY_R)
ok, data, _ = s.call("click", x=5, y=300)
check("person's reset hotkey resumes", ok, data)
for _ in range(10):
    for step in (60, -60):
        for _ in range(5):
            ui.write(e.EV_REL, e.REL_X, step)
            ui.syn()
            time.sleep(0.008)
settle()
ok, data, _ = s.call("click", x=200, y=200)
check("shaking the mouse stops it", not ok and "shake" in str(data).lower(), data)
chord(e.KEY_LEFTCTRL, e.KEY_LEFTALT, e.KEY_LEFTSHIFT, e.KEY_R)
ok, data, _ = s.call("click", x=5, y=300)
check("resume after shake", ok, data)
ui.close()

print("closing")
clear()
ok, data, _ = s.call("window_control", hwnd=hwnd, action="close")
settle(1.5)
check("close window", ok and events("closed"), data)
check("server exits when the client goes away", s.close())

print(f"\n{passed} passed, {len(failures)} failed")
for f in failures:
    print("  -", f)
sys.exit(1 if failures else 0)
