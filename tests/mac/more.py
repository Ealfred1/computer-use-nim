#!/usr/bin/env python3
"""Maps (search a public landmark) and, read-only, the chat apps.

usage: tests/mac/more.py <server>
Nothing is typed or clicked in a chat app, and only counts are printed: what an
app is showing stays on the machine.
"""
import os, re, subprocess, sys, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import apps
from apps import NotInFront, check, ref, settle

CONTROL = r"\] (button|edit|combobox|splitbutton|checkbox|link|tabitem|radio|menuitem|listitem)"


def running(app):
    return subprocess.run(["pgrep", "-f", f"/{app}.app/Contents/MacOS/"], capture_output=True).returncode == 0


def maps(s):
    print("Maps")
    ok, data = s.call("launch_app", target="Maps")
    w = s.wait_front(r"com\.apple\.Maps", 30)
    if not check("opens", ok and w is not None, s.front().get("class_name")):
        return
    settle(3)
    tree = s.tree(w["hwnd"])
    n = len(re.findall(CONTROL, tree))
    check("reads its controls", n > 3, n)
    box = next((ref(tree, *m) for m in (("edit", "Search"), ("combobox", "Search"), ("edit",)) if ref(tree, *m)), None)
    if not check("finds the search box", box is not None, n):
        return
    s.act("uia_click_ref", ref=box)
    settle()
    s.act("press_key", key="cmd+a")
    s.act("type_text", text="Eiffel Tower")
    settle(2)
    s.act("press_key", key="enter")
    settle(4)
    tree = s.tree(w["hwnd"], include_static_text=True)
    hits = sum("Eiffel" in l or "Tour Eiffel" in l for l in tree.splitlines())
    check("searches for a landmark and finds it", hits > 0, "no line mentions it")


def read_only(s, app, bundle):
    print(app, "(read only)")
    was = running(app)
    ok, data = s.call("launch_app", target=app)
    w = s.wait_front(bundle, 30)
    if not check("opens", ok and w is not None, s.front().get("class_name")):
        return
    settle(4)
    tree = s.tree(w["hwnd"])
    n, fields = len(re.findall(CONTROL, tree)), len(re.findall(r"\] (edit|combobox)", tree))
    check("reads its controls", n > 5, n)
    print(f"       ({n} controls, {fields} text fields)")


def main():
    s = apps.Server()
    try:
        for run in (lambda: maps(s), lambda: read_only(s, "Claude", r"com\.anthropic\.claude"),
                    lambda: read_only(s, "Antigravity", r"(?i)antigravity"), lambda: read_only(s, "Gemini", r"(?i)gemini")):
            try:
                run()
            except NotInFront as why:
                check("kept to its own window", False, why)
            settle(2)
    finally:
        s.p.stdin.close()
    print(f"\n{apps.passed} passed, {len(apps.failures)} failed")


if __name__ == "__main__":
    main()
