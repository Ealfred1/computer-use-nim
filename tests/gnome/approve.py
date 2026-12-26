#!/usr/bin/env python3
"""Press "Share" on GNOME's screen sharing dialog. FOR THE THROWAWAY CI MACHINE ONLY.

The server never does this, and it must never run on a computer a person uses: the
dialog exists so that the person decides.
"""
import os, sys, time
import gi
gi.require_version("Atspi", "2.0")
from gi.repository import Atspi

if os.environ.get("GITHUB_ACTIONS") != "true":
    sys.exit("approve.py only runs on a CI machine")


def nodes(node, depth=0):
    if node is None or depth > 25:
        return
    yield depth, node
    for i in range(node.get_child_count()):
        yield from nodes(node.get_child_at_index(i), depth + 1)


def dialog():
    desk = Atspi.get_desktop(0)
    for i in range(desk.get_child_count()):
        app = desk.get_child_at_index(i)
        if app and "portal" in (app.get_name() or ""):
            return app


def label(node):
    return (node.get_name() or "").replace("_", "")  # GTK marks keyboard letters with "_"


def press(node):
    action = node.get_action_iface()
    return bool(action and action.get_n_actions() and action.do_action(0))


end = time.time() + 40
while time.time() < end:
    app = dialog()
    found = list(nodes(app)) if app else []
    share = next((n for _, n in found if label(n) == "Share" and "button" in n.get_role_name()), None)
    if share:
        break
    time.sleep(0.5)
else:
    desk = Atspi.get_desktop(0)
    for i in range(desk.get_child_count()):  # say what was there instead
        app = desk.get_child_at_index(i)
        if app and "portal" in (app.get_name() or ""):
            for depth, n in nodes(app):
                if n.get_role_name() not in ("panel", "filler"):
                    print("   seen:", depth, n.get_role_name(), repr(n.get_name()))
    sys.exit("the dialog never appeared")
time.sleep(1)
for depth, n in found:
    print("   dialog:", "  " * depth, n.get_role_name(), repr(n.get_name()))
for _, n in found:
    role = n.get_role_name()
    if role in ("switch", "toggle button", "check box") and not n.get_state_set().contains(Atspi.StateType.CHECKED):
        print("   turning on", role, repr(n.get_name()), press(n))
for _, n in found:  # choose what to share
    if label(n) == "Entire Screen":
        print("   choosing the entire screen", press(n))
for _, n in list(nodes(dialog())):  # monitors appear as selectable cells
    if n.get_role_name() in ("list item", "table cell", "grid cell", "toggle button") and label(n) != "Allow Remote Interaction":
        parent = n.get_parent()
        selection = parent.get_selection_iface() if parent else None
        print("   choosing", n.get_role_name(), repr(n.get_name()),
              selection.select_child(n.get_index_in_parent()) if selection else press(n))
        break
time.sleep(1)
print("   share sensitive:", share.get_state_set().contains(Atspi.StateType.SENSITIVE), "pressed:", press(share))
