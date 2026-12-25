#!/usr/bin/env python3
"""Code editors and Xcode, each on a scratch file of this test's own.

usage: tests/mac/editors.py <server> [app names...]
It types only while a window titled with the scratch file is in front, judges the
result by what was saved to disk, never prints what else an app is showing, and
leaves the apps running.
"""
import os, re, subprocess, sys, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
sys.argv, names = sys.argv[:2], sys.argv[2:]
import apps
from apps import NotInFront, check, settle


def editor(s, app, index):
    print(app)
    name = f"cuscratch{index}{int(time.time()) % 100000}.txt"
    path = os.path.join(apps.WORK, name)
    open(path, "w").close()
    ok, data = s.call("launch_app", target=app, args=f'"{path}"')
    check("opens the file", ok, data)
    w = s.wait_front(re.escape(name), 45)
    if not check("its window is in front", w is not None, "front: " + str(s.front().get("class_name"))):
        return
    settle(4)  # editors finish loading after the window appears
    ok, data = s.act("type_text", text="alpha beta gamma")
    settle(1)
    s.act("press_key", key="cmd+s")
    settle(2)
    saved = open(path, encoding="utf-8").read().strip()
    check("types into the editor and saves", saved == "alpha beta gamma", repr(saved))
    s.act("press_key", key="cmd+a")
    s.act("type_text", text="replaced")
    s.act("press_key", key="cmd+s")
    settle(2)
    saved = open(path, encoding="utf-8").read().strip()
    check("select all and replace", saved == "replaced", repr(saved))
    tree = s.tree(w["hwnd"])
    lines = tree.splitlines()
    controls = sum(bool(re.search(r"\] (button|edit|tabitem|menuitem|checkbox)", l)) for l in lines)
    if "does not expose" in tree:
        check("says plainly that the app exposes no controls", True)
    else:
        check("reads the app's controls", controls >= 4, f"{controls} controls in {len(lines)} lines")
    print(f"       ({controls} controls; the typed text is {'' if 'replaced' in tree else 'not '}readable)")
    s.act("press_key", key="cmd+w")
    settle(1.5)


s = apps.Server()
had_clip = subprocess.run(["pbpaste"], capture_output=True).stdout
try:
    for i, app in enumerate(names or ["Visual Studio Code", "Cursor", "Zed", "Antigravity IDE", "Xcode"]):
        try:
            editor(s, app, i)
        except NotInFront as why:
            check("kept to its own window", False, why)
        except Exception as why:
            check("ran", False, repr(why))
        settle(2)
finally:
    subprocess.run(["pbcopy"], input=had_clip)
    s.p.stdin.close()
print(f"\n{apps.passed} passed, {len(apps.failures)} failed")
