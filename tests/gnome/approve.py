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


def portals():
    desk = Atspi.get_desktop(0)
    for i in range(desk.get_child_count()):
        app = desk.get_child_at_index(i)
        if app and "portal" in (app.get_name() or ""):
            yield app


def label(node):
    return (node.get_name() or "").replace("_", "")  # GTK marks keyboard letters with "_"


def press(node):
    action = node.get_action_iface()
    return bool(action and action.get_n_actions() and action.do_action(0))


end = time.time() + 40
share = None
while share is None and time.time() < end:
    time.sleep(0.5)
    found = [n for app in portals() for _, n in nodes(app)]
    share = next((n for n in found if label(n) == "Share" and "button" in n.get_role_name()), None)
if share is None:
    sys.exit("the dialog never appeared")
time.sleep(1)
for n in found:  # remote interaction, remember, and the monitor
    if n.get_role_name() in ("check box", "toggle button", "switch") and not n.get_state_set().contains(Atspi.StateType.CHECKED):
        print("   turning on", n.get_role_name(), repr(n.get_name()), press(n))
        time.sleep(0.3)
# The monitor is picked by selecting its cell in the list around the button.
for n in found:
    if n.get_role_name() != "toggle button":
        continue
    child = n
    for _ in range(6):
        parent = child.get_parent()
        if parent is None:
            break
        selection = parent.get_selection_iface()
        index = child.get_index_in_parent()
        print("   above the monitor:", parent.get_role_name(), repr(parent.get_name()), "selectable:", bool(selection),
              "index", index)
        if selection:
            print("   selected:", selection.select_child(index), "count now", selection.get_n_selected_children())
        child = parent
time.sleep(1)
print("   share sensitive:", share.get_state_set().contains(Atspi.StateType.SENSITIVE), "pressed:", press(share))
time.sleep(3)
left = [label(n) for app in portals() for _, n in nodes(app) if label(n) in ("Share", "Cancel")]
print("   dialog still open:", bool(left))
import subprocess
nodes_now = subprocess.run(["pw-cli", "ls", "Node"], capture_output=True, text=True, timeout=10)
print("   pipewire nodes:", [l.strip() for l in nodes_now.stdout.splitlines() if "node.name" in l or "media.class" in l],
      nodes_now.stderr[:200])
