#!/usr/bin/env python3
"""Every tool the other Mac tests do not reach. Run with: tests/mac/run.sh <server> --tools

It clicks and types only while one of its own two windows is in front. A power action is
requested and cancelled, and is never confirmed with its real code.
"""
import base64, json, os, subprocess, sys, threading, time, zipfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
SERVER, APP, WORK = sys.argv[1:4]
sys.argv = [sys.argv[0], SERVER]
import apps
from apps import NotInFront, check, ref, settle

LOG = os.path.join(WORK, "tools-app.log")
open(LOG, "w").close()


def events(kind):
    return [e for e in (json.loads(l) for l in open(LOG) if l.strip()) if e["e"] == kind]


class Server(apps.Server):
    def __init__(self):
        os.environ["CU_ERR"] = os.path.join(WORK, "server.log")
        self.p = __import__("subprocess").Popen([SERVER, "--no-audit-log", "--no-approval-popup"], stdin=-1, stdout=-1,
                                                stderr=open(os.environ["CU_ERR"], "a"), text=True)
        self.n, self.expect = 0, None
        self.rpc("initialize", {"protocolVersion": "2025-06-18", "capabilities": {},
                                "clientInfo": {"name": "tools", "version": "1"}})

    def image(self, tool, **args):
        res = self.rpc("tools/call", {"name": tool, "arguments": args}).get("result", {})
        data = b"".join(base64.b64decode(c["data"]) for c in res.get("content", []) if c["type"] == "image")
        return not res.get("isError", True), data, "".join(c.get("text", "") for c in res.get("content", []))


def ok_call(s, label, tool, want=None, guard=False, **args):
    ok, data = (s.act if guard else s.call)(tool, **args)
    text = json.dumps(data, ensure_ascii=False)
    check(label, ok and (want is None or want in text), data)
    return data


s = Server()
try:
    ok_call(s, "launches the test app", "launch_app", target=APP, args=f'"{LOG}" extra')
    w = s.wait_front(r"CU (Extra|Test App)", 20)
    if w is None:
        raise SystemExit("the test windows never came to the front")
    settle(1.5)

    def window(title):
        _, rows = s.call("list_windows", filter=title)
        return (rows if isinstance(rows, list) else rows["windows"])[0]

    extra, main = window("CU Extra"), window("CU Test App")

    print("looking")
    ok_call(s, "status", "get_status", "failsafe")
    ok_call(s, "screen state", "get_screen_state")
    ok_call(s, "monitors", "list_monitors", "is_primary")
    ok_call(s, "cursor position", "get_cursor_pos", '"x"')
    ok_call(s, "hotkeys", "get_hotkeys", "failsafe_trip")
    ok_call(s, "plain wait", "wait", ms=200)
    ok_call(s, "lock onto a window", "set_target_window", hwnd=main["hwnd"])
    ok_call(s, "clear the lock", "set_target_window", clear=True)
    s.call("focus_window", hwnd=main["hwnd"])
    s.expect = "CU Test App"
    settle()
    r = window("CU Test App")["rect"]
    region = {"left": r["left"], "top": r["top"], "width": r["right"] - r["left"], "height": r["bottom"] - r["top"]}
    ok, data = s.call("find_color", color="#FF0000", tolerance=30, region=region)
    found = data.get("matches", []) if isinstance(data, dict) else []
    check("finds the red square", ok and found, data)
    if found:
        m = found[0]
        x, y = m.get("x", m.get("center_x")), m.get("y", m.get("center_y"))
        ok_call(s, "samples that pixel", "sample_pixels", "FF0000", points=[[x, y]])
        ok, img, _ = s.image("loupe_at", x=x, y=y, size=80)
        check("magnifies a spot", ok and len(img) > 200)
    ok, data = s.call("extract_contours", region=region, mode="edges", max_contours=20)
    check("traces outlines", ok and "[" in json.dumps(data), data)
    threading.Timer(1.0, lambda: open(LOG + ".say", "w").write("watch this text appear")).start()
    ok, data = s.call("wait_for_screen_change", region=region, timeout_ms=5000)
    check("notices the screen changing", ok and "true" in json.dumps(data).lower(), data)
    ok, data = s.call("wait_for_screen_change", region={"left": r["left"], "top": r["top"], "width": 40, "height": 20},
                      timeout_ms=800)
    check("reports when nothing changes", "false" in json.dumps(data).lower() or "timed" in json.dumps(data).lower(), data)

    print("acting")
    ok_call(s, "click then type", "click_and_type", guard=True, x=r["left"] + 250, y=r["top"] + 40, text="combined")
    settle()
    check("the field got the text", any("combined" in e["v"] for e in events("text")), events("text"))
    ok_call(s, "a batch of actions", "run_actions", guard=True, actions=[
        {"op": "key", "key": "cmd+a"}, {"op": "type", "text": "batch"}, {"op": "wait", "ms": 200},
        {"op": "clipboard_set", "text": "from batch"}])
    settle()
    check("the batch reached the app", events("text") and events("text")[-1]["v"] == "batch", events("text")[-3:])

    print("other controls")
    s.call("focus_window", hwnd=extra["hwnd"])
    s.expect = "CU Extra"
    opener = subprocess.Popen(["sh", "-c", 'sleep 1; open -n "$0" --args "$1"', APP, LOG + "2"])
    ok_call(s, "waits for a new window", "uia_wait_window", "CU Test App", title_contains="CU Test App", timeout_ms=8000)
    opener.wait()
    subprocess.run(["pkill", "-f", LOG + "2"])
    settle(1)
    s.call("focus_window", hwnd=extra["hwnd"])
    tree = s.tree(extra["hwnd"])
    large, pop, long = ref(tree, "radio \"Large"), ref(tree, "combobox"), ref(tree, "Long text")
    check("sees the radio button, menu and text", None not in (large, pop, long), tree)
    if large is not None:
        ok_call(s, "selects a radio button", "uia_select", guard=True, ref=large)
        settle()
        check("the app saw the choice", any(e["v"] == "Large" for e in events("size")), events("size"))
    tree = s.tree(extra["hwnd"])
    pop = ref(tree, "combobox")
    if pop is not None:
        ok_call(s, "opens a pop-up menu", "uia_expand", guard=True, ref=pop, state="expand")
        settle(1)
        menu = s.tree(extra["hwnd"])
        green = ref(menu, "menuitem \"Green")
        check("lists the menu's choices", green is not None, menu)
        if green is not None:
            ok_call(s, "picks a menu choice", "uia_invoke", guard=True, ref=green)
        else:
            s.act("press_key", key="escape")
        settle(1)
        check("the app saw the menu choice", any(e["v"] == "Green" for e in events("picked")), events("picked"))
    tree = s.tree(extra["hwnd"])
    area = ref(tree, "] pane")
    if area is not None:
        before = len(events("scrolledTo"))
        ok_call(s, "scrolls a text area", "uia_scroll", guard=True, ref=area, vertical_percent=100)
        settle()
        check("the text really scrolled", len(events("scrolledTo")) > before, events("scrolledTo")[-2:])
    ask = ref(s.tree(extra["hwnd"]), "button \"Ask me")
    if ask is not None:
        s.act("uia_invoke", ref=ask)
        settle(1.5)
        ok_call(s, "detects a dialog", "uia_detect_modals", "Discard", hwnd=extra["hwnd"])
        ok_call(s, "answers a dialog", "uia_dismiss_modal", guard=True, hwnd=extra["hwnd"], button="Discard")
        settle(1)
        check("the app got the answer", any(e["v"] == "Discard" for e in events("answered")), events("answered"))

    print("Office files")
    ok_call(s, "no live sessions to begin with", "office_list_sessions")
    xl, doc, ppt = (os.path.join(WORK, n) for n in ("t.xlsx", "t.docx", "t.pptx"))
    sid = ok_call(s, "opens a spreadsheet session", "excel_open", "session")
    sid = sid.get("session", sid.get("session_id")) if isinstance(sid, dict) else sid
    book = ok_call(s, "new workbook", "excel_create_workbook", session=sid)
    wb = book.get("workbook", 1) if isinstance(book, dict) else 1
    ok_call(s, "writes cells", "excel_write_range", session=sid, workbook=wb, sheet="Sheet1", start_cell="A1", values=[["item", "qty"], ["pen", 3]])
    ok_call(s, "sets a formula", "excel_set_formula", session=sid, workbook=wb, sheet="Sheet1", cell="B3", formula="=SUM(B2:B2)")
    ok_call(s, "makes a table", "excel_create_table", session=sid, workbook=wb, sheet="Sheet1", range="A1:B2", name="Stock")
    ok_call(s, "reads cells back", "excel_read_range", "pen", session=sid, workbook=wb, sheet="Sheet1", range="A1:B2")
    ok_call(s, "saves the workbook", "excel_save", session=sid, workbook=wb, path=xl)
    ok_call(s, "closes it", "excel_close", session=sid)
    sid = ok_call(s, "reopens a session", "excel_open")
    sid = sid.get("session", sid.get("session_id")) if isinstance(sid, dict) else sid
    ok_call(s, "opens the saved workbook", "excel_open_workbook", session=sid, path=xl)
    s.call("excel_close", session=sid)
    for kind, path in (("word", doc), ("ppt", ppt)):
        sid = ok_call(s, f"opens a {kind} session", f"{kind}_open")
        sid = sid.get("session", sid.get("session_id")) if isinstance(sid, dict) else sid
        if kind == "word":
            d = ok_call(s, "new document", "word_create_document", session=sid)["document"]
            ok_call(s, "adds a heading", "word_append_heading", session=sid, document=d, level=1, text="Report")
            ok_call(s, "adds a paragraph", "word_append_paragraph", session=sid, document=d, text="old words")
            ok_call(s, "adds a table", "word_append_table", session=sid, document=d, rows=[["a", "b"], ["1", "2"]])
            ok_call(s, "replaces text", "word_replace_all", session=sid, document=d, find="old", replace="new")
            ok_call(s, "reads the text", "word_read_text", "new words", session=sid, document=d)
            ok_call(s, "saves the document", "word_save", session=sid, document=d, path=path)
        else:
            d = ok_call(s, "new presentation", "ppt_create_presentation", session=sid)["presentation"]
            n = ok_call(s, "adds a slide", "ppt_add_slide", session=sid, presentation=d, title="Plan", body_lines=["one", "two"])["slide"]
            ok_call(s, "adds speaker notes", "ppt_set_notes", session=sid, presentation=d, slide=n, notes="say this")
            ok_call(s, "saves the slides", "ppt_save", session=sid, presentation=d, path=path)
        s.call(f"{kind}_close", session=sid)
    check("all three files are valid archives", all(os.path.exists(p) and zipfile.ZipFile(p).testzip() is None for p in (xl, doc, ppt)))
    ok, data = s.call("excel_create_chart", session="x")
    check("says plainly what needs Microsoft Office", not ok and ("Windows" in str(data) or "Office" in str(data)), data)

    print("power actions (never confirmed with the real code)")
    asked = ok_call(s, "asks for approval", "request_system_action", "challenge_id",
                    action="lock_workstation", reason="test, will be cancelled")
    ok, data = s.call("confirm_system_action", challenge_id=asked.get("challenge_id", ""), code="abcdef")
    check("a wrong code is refused", not ok, data)
    ok_call(s, "cancels", "cancel_pending_power_action")
except NotInFront as why:
    check("kept to its own windows", False, why)
finally:
    s.p.stdin.close()
    __import__("subprocess").run(["pkill", "-f", APP + "/Contents/MacOS/cutest"])
print(f"\n{apps.passed} passed, {len(apps.failures)} failed")
