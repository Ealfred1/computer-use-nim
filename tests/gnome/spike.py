#!/usr/bin/env python3
"""Experiment: what does a headless GNOME Wayland session let an outside program do?"""
import json, subprocess, sys, time
import gi
gi.require_version("Gtk", "3.0")
from gi.repository import Gio, GLib

bus = Gio.bus_get_sync(Gio.BusType.SESSION)
PORTAL, PATH = "org.freedesktop.portal.Desktop", "/org/freedesktop/portal/desktop"


def call(dest, path, iface, method, args=None):
    return bus.call_sync(dest, path, iface, method, args, None, Gio.DBusCallFlags.NONE, 15000, None).unpack()


print("== portal interfaces")
for name in ("RemoteDesktop", "ScreenCast", "Screenshot", "Clipboard", "GlobalShortcuts", "InputCapture"):
    try:
        v = call(PORTAL, PATH, "org.freedesktop.DBus.Properties", "Get",
                 GLib.Variant("(ss)", (f"org.freedesktop.portal.{name}", "version")))[0]
        print(f"  {name}: version {v}")
    except GLib.Error as e:
        print(f"  {name}: missing ({e.message[:80]})")

print("== windows through our extension")
win = subprocess.Popen([sys.executable, "-c",
    "import gi; gi.require_version('Gtk','3.0'); from gi.repository import Gtk;"
    "w=Gtk.Window(title='CU spike'); w.set_default_size(400,300); w.show_all(); Gtk.main()"])
time.sleep(4)
ext = lambda m, a=None: call("org.gnome.Shell", "/org/computeruse/Windows", "org.computeruse.Windows", m, a)
try:
    rows = json.loads(ext("List")[0])
    print("  list:", rows)
    mine = next(r for r in rows if r["title"] == "CU spike")
    ext("MoveResize", GLib.Variant("(tiiii)", (mine["id"], 100, 120, 500, 350)))
    time.sleep(1)
    print("  after move:", [r for r in json.loads(ext("List")[0]) if r["id"] == mine["id"]])
    print("  focus:", ext("Focus", GLib.Variant("(t)", (mine["id"],))))
except Exception as e:
    print("  FAILED:", e)

print("== portal session (who has to approve, and does it block?)")
answers = {}
loop = GLib.MainLoop()


def on_response(_c, _s, path, _i, _n, params):
    answers[path.rsplit("/", 1)[1]] = params.unpack()
    loop.quit()


bus.signal_subscribe(PORTAL, "org.freedesktop.portal.Request", "Response", None, None,
                     Gio.DBusSignalFlags.NONE, on_response)


def request(iface, method, signature, args, token, wait=15):
    call(PORTAL, PATH, f"org.freedesktop.portal.{iface}", method, GLib.Variant(signature, args))
    end = time.time() + wait
    while token not in answers and time.time() < end:
        t = GLib.timeout_add(500, lambda: loop.quit() or False)
        loop.run()
    print(f"  {method}: {answers.get(token, 'no answer (waiting on a person)')}")
    return answers.get(token)


s = lambda x: GLib.Variant("s", x)
u = lambda x: GLib.Variant("u", x)
r = request("RemoteDesktop", "CreateSession", "(a{sv})",
            ({"handle_token": s("a"), "session_handle_token": s("cu")},), "a")
if r and r[0] == 0:
    session = r[1]["session_handle"]
    request("RemoteDesktop", "SelectDevices", "(oa{sv})",
            (session, {"handle_token": s("b"), "types": u(3), "persist_mode": u(2)}), "b")
    request("ScreenCast", "SelectSources", "(oa{sv})", (session, {"handle_token": s("c"), "types": u(1)}), "c")
    request("RemoteDesktop", "Start", "(osa{sv})", (session, "", {"handle_token": s("d")}), "d")
    print("  windows while waiting:", [(x["title"], x["app"]) for x in json.loads(ext("List")[0])])
win.kill()
