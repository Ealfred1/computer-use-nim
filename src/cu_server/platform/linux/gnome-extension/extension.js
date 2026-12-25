// GNOME Wayland gives other programs no way to list or move windows; only the shell can.
// Note: every program in your session can call this interface while it is enabled.
import Gio from 'gi://Gio';
import {Extension} from 'resource:///org/gnome/shell/extensions/extension.js';

const IFACE = `<node><interface name="org.computeruse.Windows">
  <method name="List"><arg type="s" direction="out" name="json"/></method>
  <method name="Focus"><arg type="t" direction="in" name="id"/><arg type="b" direction="out" name="ok"/></method>
  <method name="MoveResize"><arg type="t" direction="in" name="id"/>
    <arg type="i" direction="in" name="x"/><arg type="i" direction="in" name="y"/>
    <arg type="i" direction="in" name="width"/><arg type="i" direction="in" name="height"/>
    <arg type="b" direction="out" name="ok"/></method>
</interface></node>`;

const windows = () => global.get_window_actors().map(a => a.meta_window);
const find = id => windows().find(w => w.get_id() === Number(id));

export default class ComputerUse extends Extension {
    enable() {
        this._dbus = Gio.DBusExportedObject.wrapJSObject(IFACE, this);
        this._dbus.export(Gio.DBus.session, '/org/computeruse/Windows');
    }

    disable() {
        this._dbus?.unexport();
        this._dbus = null;
    }

    List() {
        const focused = global.display.focus_window;
        return JSON.stringify(windows().map(w => {
            const r = w.get_frame_rect();
            return {id: w.get_id(), pid: w.get_pid(), title: w.get_title() ?? '',
                    app: w.get_wm_class() ?? '', x: r.x, y: r.y, width: r.width, height: r.height,
                    minimized: w.minimized, focused: w === focused};
        }));
    }

    Focus(id) {
        const w = find(id);
        w?.activate(global.get_current_time());
        return !!w;
    }

    MoveResize(id, x, y, width, height) {
        const w = find(id);
        if (!w)
            return false;
        w.unminimize();
        w.move_resize_frame(true, x, y, width, height);
        return true;
    }
}
