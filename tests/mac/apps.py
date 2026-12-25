#!/usr/bin/env python3
"""Real apps on this Mac: a browser on a local page, TextEdit and Calculator.

usage: tests/mac/apps.py <server> [browser names...]
It types and clicks only while the window it opened is in front, and prints only
the parts of a screen that belong to this test.
"""
import json, os, re, subprocess, sys, tempfile, time

SERVER = sys.argv[1]
BROWSERS = sys.argv[2:] or ["Safari"]  # used when run directly
HERE = os.path.dirname(os.path.abspath(__file__))
WORK = tempfile.mkdtemp()
failures, passed = [], 0


def check(name, ok, detail=""):
    global passed
    if ok:
        passed += 1
        print("  ok  ", name)
    else:
        failures.append(name)
        print("  FAIL", name, str(detail)[:400])
    return ok


class NotInFront(Exception):
    pass


class Server:
    def __init__(self):
        self.p = subprocess.Popen([SERVER, "--no-audit-log"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  stderr=open(os.environ.get("CU_ERR", os.path.join(WORK, "server.log")), "a"), text=True)
        self.n = 0
        self.expect = None
        self.rpc("initialize", {"protocolVersion": "2025-06-18", "capabilities": {},
                                "clientInfo": {"name": "apps", "version": "1"}})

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
            return False, r["error"]["message"]
        res = r["result"]
        text = "".join(c.get("text", "") for c in res.get("content", []))
        try:
            return not res.get("isError"), json.loads(text)
        except ValueError:
            return not res.get("isError"), text

    def front(self):
        _, a = self.call("get_active_window")
        return (a.get("window") or {}) if isinstance(a, dict) else {}

    def act(self, tool, **args):
        # The front window can read as empty for a moment while an app redraws, so look again
        # briefly; nothing is sent unless the expected window is confirmed.
        w = self.wait_front(self.expect, 2.5) if self.expect else None
        if w is None:
            raise NotInFront(f"before {tool}: expected {self.expect}, in front: {self.front().get('class_name')}")
        return self.call(tool, **args)

    def wait_front(self, expect, seconds=12):
        self.expect = expect
        end = time.time() + seconds
        while time.time() < end:
            w = self.front()
            if re.search(expect, w.get("title", "") + " " + w.get("class_name", "")):
                return w
            time.sleep(0.4)
        return None

    def tree(self, hwnd, **kw):
        _, t = self.call("uia_snapshot", hwnd=hwnd, max_nodes=1500, max_depth=60, **kw)
        return t if isinstance(t, str) else t.get("tree", json.dumps(t, ensure_ascii=False))


def ref(tree, *needles):
    for line in tree.splitlines():
        if all(n in line for n in needles) and "[" in line:
            m = re.search(r"\[(\d+)\]", line)
            if m:
                return int(m.group(1))
    return None


def settle(t=0.7):
    time.sleep(t)


def browser(s, name):
    print(f"browser: {name}")
    url = "file://" + os.path.join(HERE, "page.html").replace(" ", "%20")
    ok, data = s.call("launch_app", target=name, args=url)
    check("opens the test page", ok, data)
    w = s.wait_front(r"CUTEST 000")
    if not check("the page is in front", w is not None, s.front().get("class_name")):
        return
    hwnd = w["hwnd"]
    s.expect = "CUTEST"  # the rest of the title changes as the page is used

    def title():
        return s.front().get("title", "")

    settle(1.5)
    tree = s.tree(hwnd)
    if ref(tree, "Press me") is None:  # some browsers build their page tree on first request
        settle(2)
        tree = s.tree(hwnd)
    mine = [l for l in tree.splitlines() if re.search("Press me|Message box|Secret box|Agree|password", l)]
    button, box, agree = ref(tree, "button \"Press me"), ref(tree, "edit \"Message box"), ref(tree, "checkbox \"Agree")
    check("sees the page's controls", None not in (button, box, agree), (len(tree.splitlines()), mine))
    check("page password is never shown", "hunter2" not in tree)
    if button is not None:
        ok, data = s.act("uia_invoke", ref=button)
        settle()
        check("presses a web button", ok and title().startswith("CUTEST 1"), (data, title()))
    if agree is not None:
        ok, data = s.act("uia_toggle", ref=agree)
        settle()
        check("ticks a web checkbox", ok and title().startswith("CUTEST 11"), (data, title()))
    if box is not None:
        s.act("uia_click_ref", ref=box)
        settle()
        ok, data = s.act("type_text", text="hi ✓ 9")
        settle(1)
        check("types into a web field", ok and "hi ✓ 9" in title(), (data, title()))
        s.act("press_key", key="cmd+a")
        s.act("press_key", key="delete")
        settle()
        check("select all and delete", "hi" not in title(), title())
    r = w["rect"]
    ok, data = s.act("scroll", x=(r["left"] + r["right"]) // 2, y=(r["top"] + r["bottom"]) // 2, delta_y=-10)
    settle(1)
    check("scrolls the page", ok and title().startswith("CUTEST 111"), (data, title()))
    # tab shortcuts: open a tab, close it again, land back on the page
    s.act("press_key", key="cmd+t")
    settle(1.2)
    moved = "CUTEST" not in title()
    if moved:
        s.expect = r"(?i)new tab|start page|favorites|untitled|" + re.escape(w.get("class_name", "?"))
        s.act("press_key", key="cmd+w")
        settle(1.2)
    s.expect = "CUTEST"
    check("new tab and close tab shortcuts", moved and "CUTEST" in title(), title()[:60])
    if "CUTEST" in title():
        # A browser may offer to save the page's made-up password; decline, or the tab will not close.
        no = ref(s.tree(hwnd), 'button "Not Now"')
        if no is not None:
            s.act("uia_invoke", ref=no)
            settle()
        s.act("press_key", key="cmd+w")  # close only our own tab
        settle()


def textedit(s):
    print("TextEdit")
    path = os.path.join(WORK, "cu-note.txt")
    open(path, "w").close()
    ok, data = s.call("launch_app", target="TextEdit", args=f'"{path}"')
    check("opens a file in TextEdit", ok, data)
    w = s.wait_front(r"cu-note\.txt")
    if not check("its window is in front", w is not None, s.front().get("class_name")):
        return
    settle(1)
    ok, data = s.act("type_text", text="First line ✓\nSecond line")
    settle()
    s.act("press_key", key="cmd+s")
    settle(1.5)
    saved = open(path, encoding="utf-8").read()
    check("types and saves with cmd+s", ok and saved == "First line ✓\nSecond line", repr(saved))
    for key in ("cmd+a", "cmd+c", "cmd+down", "cmd+v", "cmd+s"):
        s.act("press_key", key=key)
        settle(0.4)
    settle(1)
    saved = open(path, encoding="utf-8").read()
    check("select, copy, jump to end, paste", saved.count("First line ✓") == 2, repr(saved))
    s.act("press_key", key="cmd+z")
    settle(0.4)
    s.act("press_key", key="cmd+s")
    settle(1)
    saved = open(path, encoding="utf-8").read()
    check("undo with cmd+z", saved.count("First line ✓") == 1, repr(saved))
    tree = s.tree(w["hwnd"])
    check("reads the document through accessibility", "Second line" in tree, len(tree))
    s.act("press_key", key="cmd+w")
    settle()


def calculator(s):
    print("Calculator")
    was_open = subprocess.run(["pgrep", "-x", "Calculator"], capture_output=True).returncode == 0
    ok, data = s.call("launch_app", target="Calculator")
    w = s.wait_front(r"com\.apple\.calculator")
    if not check("opens", ok and w is not None, data):
        return
    settle(1)

    def shows(value):
        t = s.tree(w["hwnd"], include_static_text=True).replace("\u200e", "").replace(",", "")
        return re.search(rf"(?<![\d.]){value}(?![\d.])", t) is not None, t

    s.act("press_key", key="escape")
    s.act("press_key", key="escape")
    s.act("type_text", text="12*34=")
    settle()
    ok, t = shows(408)
    check("keyboard sum 12 × 34 = 408", ok, t[-400:])
    s.act("press_key", key="escape")
    s.act("press_key", key="escape")
    settle()
    t = s.tree(w["hwnd"])
    keys = [ref(t, f'"{k}"') for k in ("7",)] + [ref(t, "Add"), ref(t, '"5"'), ref(t, "Equals")]
    if check("finds its buttons", None not in keys, t[:600]):
        for k in keys:
            s.act("uia_invoke", ref=k)
            settle(0.3)
        ok, t = shows(12)
        check("button sum 7 + 5 = 12", ok, t[-400:])
    if not was_open:
        s.act("window_control", hwnd=w["hwnd"], action="close")


def main():
    s = Server()
    had_clip = subprocess.run(["pbpaste"], capture_output=True).stdout
    try:
        small = [] if os.environ.get("BROWSERS_ONLY") else [lambda: textedit(s), lambda: calculator(s)]
        for run in [*(lambda n=n: browser(s, n) for n in BROWSERS), *small]:
            try:
                run()
            except NotInFront as why:
                check("kept to its own window", False, why)
            settle(1)
    finally:
        subprocess.run(["pbcopy"], input=had_clip)
        s.p.stdin.close()
    print(f"\n{passed} passed, {len(failures)} failed")
    for f in failures:
        print("  -", f)


if __name__ == "__main__":
    main()
