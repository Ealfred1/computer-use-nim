#!/usr/bin/env python3
"""A small window that records what really reached it, one JSON object per line."""
import json, sys
import gi
gi.require_version("Gtk", "3.0")
gi.require_version("Gdk", "3.0")
from gi.repository import Gdk, Gtk

log = open(sys.argv[1], "a", buffering=1)


def rec(**event):
    log.write(json.dumps(event) + "\n")


win = Gtk.Window(title="CU Test App")
win.set_default_size(520, 420)
win.connect("destroy", lambda *_: (rec(e="closed"), Gtk.main_quit()))
box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8, margin=12)
win.add(box)

entry = Gtk.Entry()
entry.get_accessible().set_name("Message")
entry.connect("changed", lambda w: rec(e="text", v=w.get_text()))
box.pack_start(entry, False, False, 0)

secret = Gtk.Entry(visibility=False)
secret.set_text("hunter2-secret")
secret.get_accessible().set_name("Secret")
box.pack_start(secret, False, False, 0)

button = Gtk.Button(label="Press me")
button.connect("clicked", lambda *_: rec(e="pressed"))
box.pack_start(button, False, False, 0)

check = Gtk.CheckButton(label="Agree")
check.connect("toggled", lambda w: rec(e="toggled", v=w.get_active()))
box.pack_start(check, False, False, 0)

pad = Gtk.DrawingArea()
pad.set_size_request(400, 180)
pad.add_events(Gdk.EventMask.BUTTON_PRESS_MASK | Gdk.EventMask.BUTTON_RELEASE_MASK
               | Gdk.EventMask.BUTTON_MOTION_MASK | Gdk.EventMask.SCROLL_MASK)


def paint(_w, cr):
    cr.set_source_rgb(0, 0, 1)
    cr.paint()
    cr.set_source_rgb(1, 0, 0)
    cr.rectangle(40, 40, 60, 60)
    cr.fill()


def pointer(kind):
    def handler(_w, ev):
        rec(e=kind, x=round(ev.x_root), y=round(ev.y_root), button=getattr(ev, "button", 0),
            clicks=2 if ev.type == Gdk.EventType.DOUBLE_BUTTON_PRESS else 1)
        return False
    return handler


pad.connect("draw", paint)
pad.connect("button-press-event", pointer("down"))
pad.connect("button-release-event", pointer("up"))
pad.connect("motion-notify-event", pointer("motion"))
pad.connect("scroll-event", lambda _w, ev: rec(e="scroll", dir=ev.direction.value_nick))
box.pack_start(pad, True, True, 0)

win.show_all()
rec(e="ready")
Gtk.main()
