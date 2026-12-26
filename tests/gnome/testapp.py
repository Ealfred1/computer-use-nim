#!/usr/bin/env python3
"""A window with known controls that records what really reached it. usage: testapp.py <log>"""
import sys
import gi
gi.require_version("Gtk", "3.0")
gi.require_version("Gdk", "3.0")
from gi.repository import Gdk, Gtk

log = open(sys.argv[1], "a", buffering=1)


def red(_widget, cr):
    cr.set_source_rgb(1, 0, 0)
    cr.paint()


win = Gtk.Window(title="CU Wayland Test")
win.set_default_size(420, 300)
box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL)
entry = Gtk.Entry(text="hello wayland")
entry.get_accessible().set_name("Message")
entry.connect("changed", lambda e: log.write("text " + e.get_text() + "\n"))
secret = Gtk.Entry(text="hunter2-secret", visibility=False)
patch = Gtk.DrawingArea()
patch.set_size_request(60, 60)
patch.connect("draw", red)
button = Gtk.Button(label="Press me")
button.connect("clicked", lambda _b: log.write("pressed\n"))
box.pack_start(entry, False, False, 0)
box.pack_start(secret, False, False, 0)
box.pack_start(patch, False, False, 0)
box.pack_end(button, False, False, 0)
win.add(box)


def saw(_w, ev):
    if ev.type == Gdk.EventType.BUTTON_PRESS:
        log.write("saw button %s at %s\n" % (ev.get_button()[1], ev.get_root_coords()))
    elif ev.type in (Gdk.EventType.KEY_PRESS, Gdk.EventType.KEY_RELEASE):
        log.write("saw key %s %s state %d\n" % (Gdk.keyval_name(ev.keyval),
                  "down" if ev.type == Gdk.EventType.KEY_PRESS else "up", int(ev.state)))
    elif ev.type == Gdk.EventType.ENTER_NOTIFY:
        log.write("saw pointer enter at %d %d\n" % (ev.x, ev.y))
    return False


def watch(event, *_):
    saw(None, event)
    Gtk.main_do_event(event)


Gdk.Event.handler_set(watch)
win.connect("destroy", Gtk.main_quit)
win.show_all()
entry.grab_focus()
Gtk.main()
