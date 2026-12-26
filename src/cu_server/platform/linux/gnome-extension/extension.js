// GNOME Wayland gives other programs no way to list or move windows; only the shell can.
// Note: every program in your session can call this interface while it is enabled.
import Gio from 'gi://Gio';
import GLib from 'gi://GLib';
import Meta from 'gi://Meta';
import Shell from 'gi://Shell';
import St from 'gi://St';
import * as Main from 'resource:///org/gnome/shell/ui/main.js';
import {Extension} from 'resource:///org/gnome/shell/extensions/extension.js';

const IFACE = `<node><interface name="org.computeruse.Windows">
  <method name="List"><arg type="b" direction="in" name="onlyOnScreen"/><arg type="s" direction="out" name="json"/></method>
  <method name="Info"><arg type="t" direction="in" name="id"/><arg type="s" direction="out" name="title"/>
    <arg type="i" direction="out" name="x"/><arg type="i" direction="out" name="y"/></method>
  <method name="FrontPid"><arg type="i" direction="out" name="pid"/></method>
  <method name="Action"><arg type="t" direction="in" name="id"/><arg type="i" direction="in" name="action"/>
    <arg type="i" direction="in" name="x"/><arg type="i" direction="in" name="y"/>
    <arg type="i" direction="in" name="width"/><arg type="i" direction="in" name="height"/>
    <arg type="b" direction="out" name="ok"/></method>
  <method name="Monitors"><arg type="a(iiiib)" direction="out" name="monitors"/></method>
  <method name="WorkArea"><arg type="i" direction="in" name="atX"/><arg type="i" direction="in" name="atY"/>
    <arg type="i" direction="out" name="x"/><arg type="i" direction="out" name="y"/>
    <arg type="i" direction="out" name="width"/><arg type="i" direction="out" name="height"/></method>
  <method name="Pointer"><arg type="i" direction="out" name="x"/><arg type="i" direction="out" name="y"/></method>
  <method name="StopKeys"><arg type="b" direction="out" name="grabbed"/></method>
  <method name="Paste"><arg type="s" direction="in" name="text"/><arg type="b" direction="out" name="ok"/></method>
  <signal name="Stop"/><signal name="Reset"/><signal name="Beat"/>
  <signal name="Motion"><arg type="i" name="dx"/><arg type="i" name="dy"/></signal>
</interface></node>`;

// The person's emergency stop. The server never presses these three modifiers together.
const KEYS = {Stop: '<Control><Alt><Shift>Escape', Reset: '<Control><Alt><Shift>r'};

// GNOME already uses both: we borrow them while enabled and give them back afterwards.
const TAKEN = {
    Stop: ['org.gnome.desktop.wm.keybindings', 'cycle-panels-backward'],
    Reset: ['org.gnome.shell.keybindings', 'show-screen-recording-ui'],
};

function uses(name, keys) {
    const spell = k => [...k.toLowerCase().replaceAll('<ctrl>', '<control>').replaceAll('<primary>', '<control>')
        .matchAll(/<[a-z0-9]+>|[^<>]+/g)].map(m => m[0]).sort().join('');
    const [schema, key] = TAKEN[name];
    return new Gio.Settings({schema_id: schema}).get_strv(key).some(k => spell(k) === spell(keys));
}

// Numbers of the actions, shared with platform/linux/shim.c.
const FOCUS = 0, MINIMISE = 1, RESTORE = 2, CLOSE = 3, MOVE = 4;

const windows = () => global.get_window_actors().map(a => a.meta_window);
const find = id => windows().find(w => w.get_id() === Number(id));

export default class ComputerUse extends Extension {
    enable() {
        this._dbus = Gio.DBusExportedObject.wrapJSObject(IFACE, this);
        this._dbus.export(Gio.DBus.session, '/org/computeruse/Windows');

        this._grabs = new Map();
        this._borrowed = [];
        for (const [signal, keys] of Object.entries(KEYS)) {
            if (uses(signal, keys)) {
                Main.wm.setCustomKeybindingHandler(TAKEN[signal][1], Shell.ActionMode.ALL,
                    () => this._dbus.emit_signal(signal, null));
                this._borrowed.push(signal);
                continue;
            }
            const action = global.display.grab_accelerator(keys, Meta.KeyBindingFlags.NONE);
            if (action === Meta.KeyBindingAction.NONE)
                continue;
            Main.wm.allowKeybinding(Meta.external_binding_name_for_action(action), Shell.ActionMode.ALL);
            this._grabs.set(action, signal);
        }

        this._pressed = global.display.connect('accelerator-activated', (_display, action) => {
            const signal = this._grabs.get(action);
            if (signal)
                this._dbus.emit_signal(signal, null);
        });

        // Pointer movement for the shake-to-stop gesture, and a sign of life.
        let [lastX, lastY] = global.get_pointer();
        this._moves = GLib.timeout_add(GLib.PRIORITY_DEFAULT, 16, () => {
            const [x, y] = global.get_pointer();
            if (x !== lastX || y !== lastY)
                this._dbus.emit_signal('Motion', new GLib.Variant('(ii)', [x - lastX, y - lastY]));
            [lastX, lastY] = [x, y];
            return GLib.SOURCE_CONTINUE;
        });
        this._beat = GLib.timeout_add(GLib.PRIORITY_DEFAULT, 1000, () => {
            this._dbus.emit_signal('Beat', null);
            return GLib.SOURCE_CONTINUE;
        });
    }

    // Lend the clipboard to text that is about to be pasted, then give it back.
    PasteAsync([text], invocation) {
        const clipboard = St.Clipboard.get_default();
        clipboard.get_text(St.ClipboardType.CLIPBOARD, (_clipboard, old) => {
            clipboard.set_text(St.ClipboardType.CLIPBOARD, text);
            invocation.return_value(new GLib.Variant('(b)', [true]));
            GLib.timeout_add(GLib.PRIORITY_DEFAULT, 500, () => {
                clipboard.set_text(St.ClipboardType.CLIPBOARD, old ?? '');
                return GLib.SOURCE_REMOVE;
            });
        });
    }

    StopKeys() {
        return this._grabs.size + this._borrowed.length === Object.keys(KEYS).length;
    }

    disable() {
        GLib.source_remove(this._moves);
        GLib.source_remove(this._beat);
        global.display.disconnect(this._pressed);
        for (const action of this._grabs.keys())
            global.display.ungrab_accelerator(action);
        this._grabs.clear();
        if (this._borrowed.includes('Stop')) {
            Main.wm.setCustomKeybindingHandler(TAKEN.Stop[1],
                Shell.ActionMode.NORMAL | Shell.ActionMode.OVERVIEW,
                Main.wm._startSwitcher.bind(Main.wm));
        }
        if (this._borrowed.includes('Reset'))
            Meta.keybindings_set_custom_handler(TAKEN.Reset[1], null);
        this._dbus?.unexport();
        this._dbus = null;
    }

    // Front to back with the focused window first, in the shape the server reads.
    List(onlyOnScreen) {
        const focused = global.display.focus_window;
        const all = windows().reverse().sort((a, b) => (b === focused) - (a === focused));
        return JSON.stringify(all.filter(w => !onlyOnScreen || !w.minimized).map(w => {
            const r = w.get_frame_rect();
            return {id: w.get_id(), pid: w.get_pid(), title: w.get_title() ?? '',
                    owner: w.get_wm_class() ?? '', bundle: w.get_wm_class() ?? '',
                    x: r.x, y: r.y, w: r.width, h: r.height, onscreen: !w.minimized};
        }));
    }

    // Title, and where positions reported by the app itself count from.
    Info(id) {
        const w = find(id);
        if (!w)
            return ['', 0, 0];
        const r = w.get_buffer_rect();
        return [w.get_title() ?? '', r.x, r.y];
    }

    FrontPid() {
        return global.display.focus_window?.get_pid() ?? 0;
    }

    Action(id, action, x, y, width, height) {
        const w = find(id);
        if (!w)
            return false;
        const now = global.get_current_time();
        if (action === FOCUS || action === RESTORE) {
            w.unminimize();
            w.activate(now);
        } else if (action === MINIMISE) {
            w.minimize();
        } else if (action === CLOSE) {
            w.delete(now);
        } else if (action === MOVE) {
            w.unminimize();
            w.move_resize_frame(true, x, y, width, height);
        } else {
            return false;
        }
        return true;
    }

    Monitors() {
        const primary = global.display.get_primary_monitor();
        return Array.from({length: global.display.get_n_monitors()}, (_, i) => {
            const r = global.display.get_monitor_geometry(i);
            return [r.x, r.y, r.width, r.height, i === primary];
        });
    }

    WorkArea(atX, atY) {
        const d = global.display;
        let pick = d.get_primary_monitor();
        for (let i = 0; i < d.get_n_monitors(); i++) {
            const r = d.get_monitor_geometry(i);
            if (atX >= r.x && atX < r.x + r.width && atY >= r.y && atY < r.y + r.height)
                pick = i;
        }
        const a = global.workspace_manager.get_active_workspace().get_work_area_for_monitor(pick);
        return [a.x, a.y, a.width, a.height];
    }

    Pointer() {
        const [x, y] = global.get_pointer();
        return [x, y];
    }
}
