#!/usr/bin/env python3
"""Two public websites, submitting nothing but a search.

usage: tests/mac/web.py <server> [browser names...]
It acts only while the page it opened is in front, closes only that tab, and
quits nothing.
"""
import os, sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
sys.argv, browsers = sys.argv[:2], sys.argv[2:] or ["Safari", "Google Chrome", "Dia"]
import apps
from apps import NotInFront, check, ref, settle


def find(s, hwnd, *wanted, tries=4):
    tree = ""
    for _ in range(tries):
        tree = s.tree(hwnd)
        for needles in wanted:
            r = ref(tree, *needles)
            if r is not None:
                return r, tree
        settle(1.5)
    return None, tree


def example(s, browser):
    ok, data = s.call("launch_app", target=browser, args="https://example.com")
    w = s.wait_front("Example Domain", 30)
    if not check("example.com opens", ok and w is not None, s.front().get("class_name")):
        return
    settle(1)
    link, tree = find(s, w["hwnd"], ('link "Learn more',), ('link "More information',))
    if not check("finds the page's link", link is not None, len(tree.splitlines())):
        return
    s.act("uia_invoke", ref=link)
    s.expect = r"(?i)IANA|Example Domain"
    arrived = s.wait_front(r"(?i)IANA|Example Domains", 20)
    check("follows the link", arrived is not None, "no IANA page in front")
    if arrived:
        s.act("press_key", key="cmd+w")
        settle()


def wikipedia(s, browser):
    ok, data = s.call("launch_app", target=browser, args="https://en.wikipedia.org/wiki/Main_Page")
    w = s.wait_front("Wikipedia", 30)
    if not check("wikipedia.org opens", ok and w is not None, s.front().get("class_name")):
        return
    settle(2)
    box, tree = find(s, w["hwnd"], ('edit "Search Wikipedia',), ('combobox "Search Wikipedia',), ('edit "Search',))
    if not check("finds the search box", box is not None, len(tree.splitlines())):
        return
    s.expect = "Wikipedia"
    s.act("uia_click_ref", ref=box)
    settle(1)
    s.act("type_text", text="Eiffel Tower")
    settle(1)
    s.act("press_key", key="enter")
    there = s.wait_front("Eiffel Tower", 25)
    check("searches and lands on the article", there is not None, "article not in front")
    if there:
        r = there["rect"]
        ok, data = s.act("scroll", x=(r["left"] + r["right"]) // 2, y=(r["top"] + r["bottom"]) // 2, delta_y=-10)
        settle(1)
        tree = s.tree(there["hwnd"], include_static_text=True)
        check("scrolls and reads the article", ok and "tower" in tree.lower(), len(tree))
        s.act("press_key", key="cmd+w")
        settle()


s = apps.Server()
had_clip = __import__("subprocess").run(["pbpaste"], capture_output=True).stdout
try:
    for browser in browsers:
        print(browser)
        for run in (example, wikipedia):
            try:
                run(s, browser)
            except NotInFront as why:
                check("kept to its own page", False, why)
            settle()
finally:
    __import__("subprocess").run(["pbcopy"], input=had_clip)
    s.p.stdin.close()
print(f"\n{apps.passed} passed, {len(apps.failures)} failed")
