#!/usr/bin/env python3
"""A window with known controls. The button fills the bottom edge, so its position can be checked."""
import gi
gi.require_version("Gtk", "3.0")
from gi.repository import Gtk

win = Gtk.Window(title="CU Wayland Test")
win.set_default_size(420, 300)
box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL)
entry = Gtk.Entry(text="hello wayland")
entry.get_accessible().set_name("Message")
secret = Gtk.Entry(text="hunter2-secret", visibility=False)
button = Gtk.Button(label="Press me")
box.pack_start(entry, False, False, 0)
box.pack_start(secret, False, False, 0)
box.pack_end(button, False, False, 0)
win.add(box)
win.connect("destroy", Gtk.main_quit)
win.show_all()
Gtk.main()
