#!/usr/bin/env python3
"""Drive the real server on this Mac and check what reached the test window.

Before anything that types or clicks, it confirms the test window is in front and
stops if it is not, so nothing is ever sent to your own apps.
"""
import base64, json, os, subprocess, sys, time

SERVER, APP, WORK = sys.argv[1:4]
PERSON = "--person" in sys.argv
APP_LOG = os.path.join(WORK, "app log.txt")  # the space checks argument quoting
TITLE = "CU Test App"
failures, passed = [], 0
# Which screen to run on: "pixelLeft,pixelTop,pointLeft,pointTop,scale" (default: the main one at 1x).
PX, PY, PTX, PTY, SCALE = [float(v) for v in os.environ.get("CU_SCREEN", "0,0,0,0,1").split(",")]
WIN_X, WIN_Y = int(PX + 200 * SCALE), int(PY + 150 * SCALE)
WIN_W, WIN_H = int(560 * SCALE), int(480 * SCALE)
NEAR = SCALE  # the app reports whole points, so allow one of them


def check(name, ok, detail=""):
    global passed
    if ok:
        passed += 1
        print("  ok  ", name)
    else:
        failures.append(name)
        print("  FAIL", name, str(detail)[:700])


class Server:
    def __init__(self):
        self.err = open(os.path.join(WORK, "server.log"), "a")
        self.p = subprocess.Popen([SERVER, "--no-audit-log"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  stderr=self.err, text=True)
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

    def act(self, tool, **args):
        """A call that reaches the desktop: only while the test window is in front."""
        _, active, _ = self.call("get_active_window")
        if TITLE not in json.dumps(active):
            raise SystemExit(f"stopping before {tool}: the test window is no longer in front; in front: {str(active)[:300]}")
        return self.call(tool, **args)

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
    for e in out:  # the app speaks macOS points; the server speaks pixels
        if "x" in e:
            e["x"] = round(PX + (e["x"] - PTX) * SCALE)
            e["y"] = round(PY + (e["y"] - PTY) * SCALE)
    return [e for e in out if kind is None or e["e"] == kind]


def clear():
    open(APP_LOG, "w").close()


def settle(t=0.5):
    time.sleep(t)


def say(text):
    """Show the person what to do, in the test window and here."""
    print("  >>>", text)
    with open(APP_LOG + ".say", "w") as f:
        f.write(text)


def find_line(tree, *needles):
    for line in tree.splitlines():
        if all(n in line for n in needles):
            return int(line.split("[", 1)[1].split("]", 1)[0])
    return None


clear()
s = Server()
tools = s.rpc("tools/list", {})["result"]["tools"]
check("lists all 95 tools", len(tools) == 95, len(tools))

print("opening the test window")
ok, data, _ = s.call("launch_app", target=APP, args=f'"{APP_LOG}"')
check("launch_app with a quoted path", ok, data)
ok, data, _ = s.call("wait_for_window", title=TITLE, timeout_ms=15000)
check("wait_for_window", ok and TITLE in json.dumps(data), data)
settle(1.5)
ok, wins, _ = s.call("list_windows", filter=TITLE)
rows = wins if isinstance(wins, list) else wins.get("windows", []) if isinstance(wins, dict) else []
hwnd = rows[0]["hwnd"] if rows else 0
if not hwnd:
    sys.exit(f"the test window never appeared, so nothing else can be checked: {wins}")
check("the app received its argument", any(e["e"] == "ready" for e in events()), events())
ok, data, _ = s.call("focus_window", hwnd=hwnd)
check("focus_window", ok, data)
settle()
ok, data, _ = s.act("move_window", hwnd=hwnd, x=WIN_X, y=WIN_Y, width=WIN_W, height=WIN_H)
check("move_window", ok, data)
settle(1)
ok, wins, _ = s.call("list_windows", filter=TITLE)
rect = json.dumps(wins)
check("window really moved", f'"left": {WIN_X},' in rect and f'"top": {WIN_Y},' in rect, wins)
REGION = {"left": WIN_X, "top": WIN_Y, "width": WIN_W, "height": WIN_H}  # never capture more than the test window

print("screen")
ok, st, _ = s.call("get_screen_state", include_monitors=True)
check("screen state", ok, st)
for fmt, magic in (("png", b"\x89PNG"), ("jpeg", b"\xff\xd8\xff")):
    ok, data, img = s.call("screenshot", format=fmt, region=REGION)
    check(f"screenshot as {fmt}", ok and img is not None and img.startswith(magic), data)
    if img:
        open(os.path.join(WORK, f"shot.{fmt}"), "wb").write(img)

print("seeing and clicking: coordinates must round-trip")
clear()
ok, found, _ = s.call("find_color", color="#ff0000", tolerance=60, max_matches=1, stride=2, region=REGION)
m = (found.get("matches") or [None])[0] if isinstance(found, dict) else None
check("find_color sees the red square", ok and m is not None, found)
if m:
    x, y = m.get("x", m.get("cx")), m.get("y", m.get("cy"))
    ok, data, _ = s.act("click", x=x, y=y)
    settle()
    d = events("down")
    check("click lands where the colour was seen", ok and d and abs(d[0]["x"] - x) <= NEAR and abs(d[0]["y"] - y) <= NEAR,
          (x, y, d, data))
    ok, px, _ = s.call("sample_pixels", points=[[x, y]])
    check("sample_pixels answers", ok, px)
    settle(0.8)
    clear()
    s.act("click", x=x, y=y, double_click=True)
    settle()
    check("double click", any(e["clicks"] == 2 for e in events("down")), events())
    settle(0.8)
    clear()
    s.act("click", x=x, y=y, button="right")
    settle()
    check("right click", any(e["button"] == 3 for e in events("down")), events())
    s.act("press_key", key="escape")
    settle(0.8)
    clear()
    ok, data, _ = s.act("drag", x1=x, y1=y, x2=x + 120, y2=y + 60, duration_ms=200)
    settle()
    up = events("up")
    check("drag presses, moves and releases", ok and len(events("motion")) > 3 and up
          and abs(up[-1]["x"] - (x + 120)) <= NEAR and abs(up[-1]["y"] - (y + 60)) <= NEAR, (data, up, len(events("motion"))))
    clear()
    ok, data, _ = s.act("scroll", x=x, y=y, delta_y=-3)
    s.act("scroll", x=x, y=y, delta_y=2)
    settle()
    dirs = [e["dir"] for e in events("scroll")]
    check("scroll up and down", ok and "up" in dirs and "down" in dirs, dirs)
    clear()
    ok, data, _ = s.act("draw_path", strokes=[f"M {x} {y} L {x+100} {y} L {x+100} {y+50}"], speed_px_per_sec=600)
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
    ok, data, _ = s.act("uia_invoke", ref=button)
    settle()
    check("uia_invoke presses the button", ok and events("pressed"), data)
    clear()
    ok, data, _ = s.act("uia_toggle", ref=agree)
    settle()
    check("uia_toggle ticks the box", ok and events("toggled") and events("toggled")[-1]["v"] is True, data)
    ok, data, _ = s.act("uia_set_value", ref=message, value="set by ref ✓")
    settle()
    ok2, read, _ = s.call("uia_read_text", ref=message)
    check("uia_set_value and uia_read_text", ok and ok2 and "set by ref" in json.dumps(read, ensure_ascii=False),
          (data, read))
    clear()
    ok, data, _ = s.act("uia_click_ref", ref=button)
    settle()
    check("uia_click_ref clicks the real button", ok and events("pressed"), data)

print("keyboard and clipboard")
had_clip = subprocess.run(["pbpaste"], capture_output=True).stdout  # text only; put back afterwards
if message is not None:
    try:
        s.act("uia_click_ref", ref=message)
        s.act("press_key", key="cmd+a")
        s.act("press_key", key="delete")
        typed = "Hello, World! Ünïcode €✓ 世界 {}<>"
        clear()
        ok, data, _ = s.act("type_text", text=typed)
        settle(1)
        got = events("text")[-1]["v"] if events("text") else ""
        check("type_text including unicode", ok and got == typed, (got, data))
        s.act("press_key", key="cmd+a")
        s.act("press_key", key="cmd+c")
        settle()
        ok, clip, _ = s.call("clipboard_get")
        check("copy with shortcut, read clipboard", ok and typed in json.dumps(clip, ensure_ascii=False), clip)
        ok, data, _ = s.act("clipboard_set", text="pasted ✓ text")
        s.act("press_key", key="cmd+a")
        s.act("press_key", key="cmd+v")
        settle()
        got = events("text")[-1]["v"] if events("text") else ""
        check("clipboard_set then paste", ok and got == "pasted ✓ text", (got, data))
    finally:
        subprocess.run(["pbcopy"], input=had_clip)

if PERSON:
    print("a person taking over: this part needs your hands")

    def refused_within(seconds):
        deadline = time.time() + seconds
        while time.time() < deadline:
            ok, data, _ = s.act("move", x=300, y=300)
            if not ok:
                return str(data)
            time.sleep(0.5)
        return ""

    say("Press Control + Option + Shift + Escape")
    why = refused_within(90)
    check("your stop hotkey blocks input", "hotkey" in why.lower(), why)
    ok, data, _ = s.call("reset_failsafe")
    check("the agent cannot clear your stop", not ok, data)
    say("Stopped. Now press Control + Option + Shift + R")
    deadline = time.time() + 90
    ok = False
    while time.time() < deadline and not ok:
        ok, data, _ = s.act("move", x=300, y=300)
        time.sleep(0.5)
    check("your reset hotkey resumes", ok, data)
    say("Resumed. Now shake the mouse hard, left and right")
    why = refused_within(90)
    check("shaking the mouse stops it", "shake" in why.lower(), why)
    say("Stopped. Press Control + Option + Shift + R once more")
    deadline = time.time() + 90
    ok = False
    while time.time() < deadline and not ok:
        ok, data, _ = s.act("move", x=300, y=300)
        time.sleep(0.5)
    check("resume after the shake", ok, data)
    say("All done. Thank you.")

print("window control")
ok, data, _ = s.act("window_control", hwnd=hwnd, action="minimize")
settle(1.2)
ok_r, data_r, _ = s.call("window_control", hwnd=hwnd, action="restore")
settle(1.2)
_, act, _ = s.call("get_active_window")
check("minimize and restore", ok and ok_r and TITLE in json.dumps(act), (data, data_r, act))
clear()
ok, data, _ = s.act("window_control", hwnd=hwnd, action="close")
settle(1.5)
check("close window", ok and events("closed"), data)
check("server exits when the client goes away", s.close())

print(f"\n{passed} passed, {len(failures)} failed")
for f in failures:
    print("  -", f)
print("screenshots and logs:", WORK)
sys.exit(1 if failures else 0)
