// Linux (X11) implementation of the same C interface as ../macos/shim.m.
// Build needs: libx11 libxtst libxi libxrandr libpng libturbojpeg at-spi2-core.
#define _GNU_SOURCE
#include <X11/Xlib.h>
#include <X11/Xutil.h>
#include <X11/Xatom.h>
#include <X11/keysym.h>
#include <X11/extensions/XTest.h>
#include <X11/extensions/XInput2.h>
#include <X11/extensions/Xrandr.h>
#include <atspi/atspi.h>
#include <gio/gio.h>
#include <png.h>
#include <turbojpeg.h>
#include <poll.h>
#include <signal.h>
#include <spawn.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

extern char **environ;

typedef struct { uint32_t id; double x, y, w, h, scale; int32_t isMain; } CuDisplay;
typedef void (*CuTapFn)(void *ctx, int kind, int code, int dx, int dy, double x, double y);

void cu_free(void *p) { free(p); }

static Display *gDpy;
static int cu_ignore_x_error(Display *d, XErrorEvent *e) { (void)d; (void)e; return 0; }

__attribute__((constructor)) static void cu_x_init(void) {
  XInitThreads();
  signal(SIGPIPE, SIG_IGN);
}

static Display *dpy(void) {
  if (!gDpy) {
    gDpy = XOpenDisplay(NULL);
    if (gDpy) XSetErrorHandler(cu_ignore_x_error);
  }
  return gDpy;
}

// ---- GNOME Wayland ------------------------------------------------------------
// Screenshots and input are in wayland.c.
int cu_wl_ready(char *err, int errLen);
int cu_wl_capture(double x, double y, double w, double h, int wPx, int hPx, uint8_t *out, char *err, int errLen);
void cu_wl_motion(double x, double y);
void cu_wl_button(int button, int down);
void cu_wl_scroll(int axis, int steps);
void cu_wl_key(uint32_t keysym, int down);
static void wl_paste(const char *text);

// A Wayland program may not look at other windows, so our GNOME Shell extension answers.
int cu_wayland(void) {
  const char *type = getenv("XDG_SESSION_TYPE");
  if (type) return strcmp(type, "wayland") == 0;
  return getenv("WAYLAND_DISPLAY") != NULL;
}

static GVariant *ask_shell(const char *method, GVariant *args) {
  GDBusConnection *bus = g_bus_get_sync(G_BUS_TYPE_SESSION, NULL, NULL);
  if (!bus) {
    if (args) g_variant_unref(g_variant_ref_sink(args));
    return NULL;
  }
  GVariant *out = g_dbus_connection_call_sync(bus, "org.gnome.Shell", "/org/computeruse/Windows",
      "org.computeruse.Windows", method, args, NULL, G_DBUS_CALL_FLAGS_NONE, 3000, NULL, NULL);
  g_object_unref(bus);
  return out;
}

static int gPasteFailed;

// GNOME drops characters the layout lacks, so they are pasted. The extension puts the
// person's clipboard text back itself, so it never leaves the shell.
static void wl_paste(const char *text) {
  GVariant *r = ask_shell("Paste", g_variant_new("(s)", text));
  if (!r) {
    gPasteFailed = 1;
    return;
  }
  g_variant_unref(r);
  usleep(50000);
  cu_wl_key(0xffe3, 1);
  usleep(10000);
  cu_wl_key('v', 1);
  cu_wl_key('v', 0);
  cu_wl_key(0xffe3, 0);
  usleep(700000);  // until the clipboard is back
}

int cu_wl_paste_failed(void) {
  int failed = gPasteFailed;
  gPasteFailed = 0;
  return failed;
}

// Permissions do not exist on X11: the question is only whether there is an X11 screen.
// On Wayland the portal asks the person when first needed, and its errors say so.
int cu_permission(int kind, int request) {
  (void)kind; (void)request;
  if (cu_wayland()) return 1;
  return dpy() != NULL;
}

// ---- displays and capture ---------------------------------------------------
int cu_displays(CuDisplay *out, int max) {
  if (cu_wayland()) {
    GVariant *r = ask_shell("Monitors", NULL);
    if (!r) return 0;
    GVariantIter *it;
    int x, y, w, h, count = 0;
    gboolean primary;
    g_variant_get(r, "(a(iiiib))", &it);
    while (count < max && g_variant_iter_next(it, "(iiiib)", &x, &y, &w, &h, &primary)) {
      out[count] = (CuDisplay){(uint32_t)(count + 1), x, y, w, h, 1.0, primary};
      count++;
    }
    g_variant_iter_free(it);
    g_variant_unref(r);
    return count;
  }
  Display *d = dpy();
  if (!d) return 0;
  int n = 0, count = 0;
  XRRMonitorInfo *m = XRRGetMonitors(d, DefaultRootWindow(d), True, &n);
  for (int i = 0; i < n && count < max; i++)
    out[count++] = (CuDisplay){(uint32_t)(i + 1), m[i].x, m[i].y, m[i].width, m[i].height, 1.0, m[i].primary};
  if (m) XRRFreeMonitors(m);
  if (count == 0 && max > 0) {
    int s = DefaultScreen(d);
    out[count++] = (CuDisplay){1, 0, 0, DisplayWidth(d, s), DisplayHeight(d, s), 1.0, 1};
  }
  int hasMain = 0;
  for (int i = 0; i < count; i++) hasMain |= out[i].isMain;
  if (!hasMain && count > 0) out[0].isMain = 1;
  return count;
}

int cu_capture(uint32_t displayId, double x, double y, double w, double h,
               int wPx, int hPx, uint8_t *out, char *err, int errLen) {
  CuDisplay list[16];
  int n = cu_displays(list, 16);
  if (cu_wayland()) {
    for (int i = 0; i < n; i++)
      if (list[i].id == displayId)
        return cu_wl_capture(list[i].x + x, list[i].y + y, w, h, wPx, hPx, out, err, errLen);
    snprintf(err, errLen, "display not found");
    return 1;
  }
  for (int i = 0; i < n; i++) {
    if (list[i].id != displayId) continue;
    XImage *img = XGetImage(dpy(), DefaultRootWindow(dpy()), (int)(list[i].x + x), (int)(list[i].y + y),
                            wPx, hPx, AllPlanes, ZPixmap);
    if (!img) { snprintf(err, errLen, "XGetImage failed"); return 2; }
    if (img->bits_per_pixel != 32) {
      snprintf(err, errLen, "unsupported screen depth %d", img->bits_per_pixel);
      XDestroyImage(img);
      return 3;
    }
    for (int row = 0; row < hPx; row++) {
      uint8_t *dst = out + (size_t)row * wPx * 4;
      memcpy(dst, img->data + (size_t)row * img->bytes_per_line, (size_t)wPx * 4);
      for (int c = 0; c < wPx; c++) dst[c * 4 + 3] = 255;
    }
    XDestroyImage(img);
    return 0;
  }
  snprintf(err, errLen, "display not found");
  return 1;
}

int cu_encode(const uint8_t *bgra, int w, int h, int jpeg, int quality, uint8_t **out, size_t *outLen) {
  if (jpeg) {
    tjhandle tj = tjInitCompress();
    unsigned char *buf = NULL;
    unsigned long len = 0;
    int rc = tjCompress2(tj, bgra, w, 0, h, TJPF_BGRA, &buf, &len, TJSAMP_420, quality, 0);
    if (rc == 0) {
      *out = malloc(len);
      memcpy(*out, buf, len);
      *outLen = len;
    }
    tjFree(buf);
    tjDestroy(tj);
    return rc != 0;
  }
  png_image img = {0};
  img.version = PNG_IMAGE_VERSION;
  img.width = w;
  img.height = h;
  img.format = PNG_FORMAT_BGRA;
  png_alloc_size_t len = 0;
  if (!png_image_write_to_memory(&img, NULL, &len, 0, bgra, 0, NULL)) return 1;
  *out = malloc(len);
  if (!png_image_write_to_memory(&img, *out, &len, 0, bgra, 0, NULL)) return 1;
  *outLen = len;
  return 0;
}

// ---- input ------------------------------------------------------------------
void cu_cursor(double *x, double *y) {
  Window r, c;
  int rx = 0, ry = 0, wx, wy;
  unsigned mask;
  if (cu_wayland()) {
    GVariant *v = ask_shell("Pointer", NULL);
    if (v) {
      g_variant_get(v, "(ii)", &rx, &ry);
      g_variant_unref(v);
    }
  } else if (dpy()) XQueryPointer(dpy(), DefaultRootWindow(dpy()), &r, &c, &rx, &ry, &wx, &wy, &mask);
  *x = rx;
  *y = ry;
}

void cu_mouse(int action, int button, double x, double y, int clickCount, uint64_t flags) {
  (void)clickCount; (void)flags;
  if (cu_wayland()) {
    cu_wl_motion(x, y);
    if (action == 1) cu_wl_button(button, 1);
    if (action == 2) cu_wl_button(button, 0);
    return;
  }
  Display *d = dpy();
  if (!d) return;
  XTestFakeMotionEvent(d, -1, (int)x, (int)y, CurrentTime);
  unsigned b = button == 1 ? 3 : button == 2 ? 2 : 1;
  if (action == 1) XTestFakeButtonEvent(d, b, True, CurrentTime);
  if (action == 2) XTestFakeButtonEvent(d, b, False, CurrentTime);
  XSync(d, False);
}

static void cu_wheel(unsigned button, int times) {
  for (int i = 0; i < times && i < 100; i++) {
    XTestFakeButtonEvent(dpy(), button, True, CurrentTime);
    XTestFakeButtonEvent(dpy(), button, False, CurrentTime);
  }
}

void cu_scroll(int dy, int dx, uint64_t flags) {
  (void)flags;
  if (cu_wayland()) {  // as on X11, positive means up and left
    cu_wl_scroll(0, -dy);
    cu_wl_scroll(1, -dx);
    return;
  }
  if (!dpy()) return;
  if (dy) cu_wheel(dy > 0 ? 4 : 5, abs(dy));
  if (dx) cu_wheel(dx > 0 ? 6 : 7, abs(dx));
  XSync(dpy(), False);
}

// `code` is an X keysym on Linux.
void cu_key(uint16_t code, int down, uint64_t flags) {
  (void)flags;
  if (cu_wayland()) {
    cu_wl_key(code, down);
    return;
  }
  Display *d = dpy();
  if (!d) return;
  KeyCode kc = XKeysymToKeycode(d, code);
  if (kc) XTestFakeKeyEvent(d, kc, down != 0, CurrentTime);
  XSync(d, False);
}

static void cu_tap_code(KeyCode kc) {
  XTestFakeKeyEvent(dpy(), kc, True, CurrentTime);
  XTestFakeKeyEvent(dpy(), kc, False, CurrentTime);
}

// The level (0 plain, 1 shifted) at which the current layout already types `ks`, or -1.
static int layout_level(Display *d, KeySym ks, KeyCode *kc) {
  *kc = XKeysymToKeycode(d, ks);
  if (!*kc) return -1;
  int count = 0, level = -1;
  KeySym *s = XGetKeyboardMapping(d, *kc, 1, &count);
  if (count > 0 && s[0] == ks) level = 0;
  else if (count > 1 && s[1] == ks) level = 1;
  else if (count > 1 && s[1] == NoSymbol && ks >= 'A' && ks <= 'Z') level = 1;
  XFree(s);
  return level;
}

// Type characters the layout may not have by lending them spare keys. A toolkit reads
// the keymap some time after the key arrives, so a whole batch is assigned up front and
// never changed until the app has had time to read it.
void cu_unicode(const uint16_t *units, int n) {
  if (cu_wayland()) {
    // Plain ASCII is typed; anything else may be missing from the layout, where GNOME
    // drops it silently, so runs of it are pasted.
    GString *other = g_string_new(NULL);
    for (int i = 0; i <= n; i++) {
      uint32_t cp = i < n ? units[i] : 0;
      if (cp >= 0xD800 && cp < 0xDC00 && i + 1 < n) cp = 0x10000 + ((cp - 0xD800) << 10) + (units[++i] - 0xDC00);
      if (cp >= 0x80) {
        g_string_append_unichar(other, cp);
        continue;
      }
      if (other->len) {
        wl_paste(other->str);
        g_string_truncate(other, 0);
      }
      if (i >= n) break;
      uint32_t sym = cp == '\n' || cp == '\r' ? XK_Return : cp == '\t' ? XK_Tab : cp;
      cu_wl_key(sym, 1);
      cu_wl_key(sym, 0);
      usleep(4000);
    }
    g_string_free(other, TRUE);
    return;
  }
  Display *d = dpy();
  if (!d || n <= 0) return;
  KeySym *text = malloc(sizeof(KeySym) * n);
  int len = 0;
  for (int i = 0; i < n; i++) {
    uint32_t cp = units[i];
    if (cp >= 0xD800 && cp < 0xDC00 && i + 1 < n) cp = 0x10000 + ((cp - 0xD800) << 10) + (units[++i] - 0xDC00);
    text[len++] = cp == '\n' || cp == '\r' ? XK_Return : cp == '\t' ? XK_Tab : cp < 0x100 ? cp : (0x01000000 | cp);
  }
  int lo, hi, per;
  XDisplayKeycodes(d, &lo, &hi);
  KeySym *map = XGetKeyboardMapping(d, lo, hi - lo + 1, &per);
  KeyCode spare[64];
  KeySym held[64];
  int nspare = 0;
  for (int k = hi; k >= lo && nspare < 64; k--) {
    int used = 0;
    for (int i = 0; i < per; i++) used |= map[(k - lo) * per + i] != NoSymbol;
    if (!used) spare[nspare++] = k;
  }
  XFree(map);
  KeyCode shift = XKeysymToKeycode(d, XK_Shift_L);
  int start = 0, borrowed = 0;
  while (start < len) {
    // How far can we go before we run out of spare keys?
    int used = 0, end = start;
    for (; end < len; end++) {
      KeyCode kc;
      if (layout_level(d, text[end], &kc) >= 0) {
        int isSpare = 0;
        for (int i = 0; i < borrowed; i++) isSpare |= spare[i] == kc;
        if (!isSpare) continue;
      }
      int seen = 0;
      for (int i = 0; i < used; i++) seen |= held[i] == text[end];
      if (seen) continue;
      if (used >= nspare) break;
      held[used++] = text[end];
    }
    for (int i = 0; i < used; i++) {
      KeySym both[2] = {held[i], held[i]};
      XChangeKeyboardMapping(d, spare[i], 2, both, 1);
    }
    if (used > borrowed) borrowed = used;
    XSync(d, False);
    if (used) usleep(60000);
    for (int i = start; i < end; i++) {
      KeyCode kc = 0;
      int level = 0, found = 0;
      for (int k = 0; k < used && !found; k++)
        if (held[k] == text[i]) { kc = spare[k]; found = 1; }
      if (!found) level = layout_level(d, text[i], &kc);
      if (level < 0) continue;  // no spare keys at all
      if (level) XTestFakeKeyEvent(d, shift, True, CurrentTime);
      cu_tap_code(kc);
      if (level) XTestFakeKeyEvent(d, shift, False, CurrentTime);
    }
    XSync(d, False);
    if (used) usleep(150000);
    if (end == start) break;
    start = end;
  }
  for (int i = 0; i < borrowed; i++) {
    KeySym none[2] = {NoSymbol, NoSymbol};
    XChangeKeyboardMapping(d, spare[i], 2, none, 1);
  }
  XSync(d, False);
  free(text);
}

// ---- clipboard (through xclip, which keeps serving the text after we return) --
char *cu_clipboard_get(void) {
  FILE *p = popen("xclip -selection clipboard -o 2>/dev/null", "r");
  size_t len = 0, cap = 4096;
  char *out = malloc(cap);
  if (p) {
    size_t got;
    while ((got = fread(out + len, 1, cap - len - 1, p)) > 0) {
      len += got;
      if (cap - len < 1024) out = realloc(out, cap *= 2);
    }
    pclose(p);
  }
  out[len] = 0;
  return out;
}

int cu_clipboard_set(const char *text) {
  FILE *p = popen("xclip -selection clipboard -i >/dev/null 2>&1", "w");
  if (!p) return 0;
  size_t n = strlen(text);
  int ok = fwrite(text, 1, n, p) == n;
  return pclose(p) == 0 && ok;
}

// ---- windows ----------------------------------------------------------------
static Atom atom(const char *n) { return XInternAtom(dpy(), n, False); }

static void *prop(Window w, const char *name, unsigned long *count) {
  Atom type;
  int fmt;
  unsigned long n = 0, left;
  unsigned char *data = NULL;
  if (XGetWindowProperty(dpy(), w, atom(name), 0, 65536, False, AnyPropertyType, &type, &fmt, &n, &left, &data) != Success || !n) {
    if (data) XFree(data);
    if (count) *count = 0;
    return NULL;
  }
  if (count) *count = n;
  return data;
}

static unsigned long cardinal(Window w, const char *name) {
  unsigned long *v = prop(w, name, NULL), out = v ? v[0] : 0;
  if (v) XFree(v);
  return out;
}

typedef struct { char *p; size_t len, cap; } Buf;

static void put(Buf *b, const char *s) {
  size_t n = strlen(s);
  if (b->len + n + 1 > b->cap) b->p = realloc(b->p, b->cap = (b->len + n + 1) * 2);
  memcpy(b->p + b->len, s, n + 1);
  b->len += n;
}

static void put_str(Buf *b, const char *s) {
  put(b, "\"");
  for (const unsigned char *c = (const unsigned char *)(s ? s : ""); *c; c++) {
    char tmp[8];
    if (*c == '"' || *c == '\\') snprintf(tmp, sizeof tmp, "\\%c", *c);
    else if (*c < 0x20) snprintf(tmp, sizeof tmp, "\\u%04x", *c);
    else snprintf(tmp, sizeof tmp, "%c", *c);
    put(b, tmp);
  }
  put(b, "\"");
}

static void put_num(Buf *b, const char *key, double v) {
  char tmp[64];
  snprintf(tmp, sizeof tmp, ",\"%s\":%.0f", key, v);
  put(b, tmp);
}

static void frame_extents(Window w, long *l, long *r, long *t, long *bt) {
  unsigned long n = 0, *e = prop(w, "_NET_FRAME_EXTENTS", &n);
  *l = *r = *t = *bt = 0;
  if (e && n >= 4) { *l = e[0]; *r = e[1]; *t = e[2]; *bt = e[3]; }
  if (e) XFree(e);
}

static int put_window(Buf *b, Window w, int onlyOnScreen, int *count) {
  XWindowAttributes a;
  if (!XGetWindowAttributes(dpy(), w, &a)) return 0;
  unsigned long n = 0;
  Atom *state = prop(w, "_NET_WM_STATE", &n);
  int hidden = 0;
  for (unsigned long i = 0; i < n; i++) hidden |= state[i] == atom("_NET_WM_STATE_HIDDEN");
  if (state) XFree(state);
  int onscreen = a.map_state == IsViewable && !hidden;
  if (onlyOnScreen && !onscreen) return 0;
  if (a.width < 40 || a.height < 40) return 0;
  int x = 0, y = 0;
  Window child;
  XTranslateCoordinates(dpy(), w, DefaultRootWindow(dpy()), 0, 0, &x, &y, &child);
  long l, r, t, bt;
  frame_extents(w, &l, &r, &t, &bt);
  char *title = prop(w, "_NET_WM_NAME", NULL);
  if (!title) title = prop(w, "WM_NAME", NULL);
  XClassHint hint = {0};
  XGetClassHint(dpy(), w, &hint);
  if ((*count)++) put(b, ",");
  put(b, "{\"title\":");
  put_str(b, title);
  put(b, ",\"owner\":");
  put_str(b, hint.res_class);
  put(b, ",\"bundle\":");
  put_str(b, hint.res_name);
  put_num(b, "id", w);
  put_num(b, "pid", cardinal(w, "_NET_WM_PID"));
  put_num(b, "x", x - l);
  put_num(b, "y", y - t);
  put_num(b, "w", a.width + l + r);
  put_num(b, "h", a.height + t + bt);
  put(b, onscreen ? ",\"onscreen\":true}" : ",\"onscreen\":false}");
  if (title) XFree(title);
  if (hint.res_name) XFree(hint.res_name);
  if (hint.res_class) XFree(hint.res_class);
  return 1;
}

// Front to back, with the focused window first.
char *cu_windows(int onlyOnScreen) {
  if (cu_wayland()) {
    GVariant *r = ask_shell("List", g_variant_new("(b)", onlyOnScreen != 0));
    if (!r) return NULL;
    char *json = NULL;
    g_variant_get(r, "(s)", &json);  // g_malloc and malloc are the same allocator
    g_variant_unref(r);
    return json;
  }
  Buf b = {0};
  put(&b, "[");
  if (dpy()) {
    Window root = DefaultRootWindow(dpy()), active = cardinal(root, "_NET_ACTIVE_WINDOW");
    unsigned long n = 0;
    Window *list = prop(root, "_NET_CLIENT_LIST_STACKING", &n);
    if (!list) list = prop(root, "_NET_CLIENT_LIST", &n);
    int count = 0;
    if (active) put_window(&b, active, onlyOnScreen, &count);
    for (long i = (long)n - 1; i >= 0; i--)
      if (list[i] != active) put_window(&b, list[i], onlyOnScreen, &count);
    if (list) XFree(list);
  }
  put(&b, "]");
  return b.p;
}

int cu_front_pid(void) {
  if (cu_wayland()) {
    int pid = 0;
    GVariant *r = ask_shell("FrontPid", NULL);
    if (r) {
      g_variant_get(r, "(i)", &pid);
      g_variant_unref(r);
    }
    return pid;
  }
  if (!dpy()) return 0;
  Window active = cardinal(DefaultRootWindow(dpy()), "_NET_ACTIVE_WINDOW");
  return active ? (int)cardinal(active, "_NET_WM_PID") : 0;
}

static void client_message(Window w, const char *type, long a, long b, long c, long d, long e) {
  XEvent ev = {0};
  ev.xclient.type = ClientMessage;
  ev.xclient.window = w;
  ev.xclient.message_type = atom(type);
  ev.xclient.format = 32;
  long v[5] = {a, b, c, d, e};
  memcpy(ev.xclient.data.l, v, sizeof v);
  XSendEvent(dpy(), DefaultRootWindow(dpy()), False, SubstructureRedirectMask | SubstructureNotifyMask, &ev);
}

int cu_window_action(int pid, uint32_t wid, int action, double x, double y, double w, double h) {
  (void)pid;
  if (cu_wayland()) {
    gboolean ok = FALSE;
    GVariant *r = ask_shell("Action", g_variant_new("(tiiiii)", (guint64)wid, action, (int)x, (int)y, (int)w, (int)h));
    if (r) {
      g_variant_get(r, "(b)", &ok);
      g_variant_unref(r);
    }
    return ok;
  }
  if (!dpy() || !wid) return 0;
  if (action == 0 || action == 2) {
    XMapRaised(dpy(), wid);
    client_message(wid, "_NET_ACTIVE_WINDOW", 2, CurrentTime, 0, 0, 0);
  } else if (action == 1) {
    XIconifyWindow(dpy(), wid, DefaultScreen(dpy()));
  } else if (action == 3) {
    client_message(wid, "_NET_CLOSE_WINDOW", CurrentTime, 2, 0, 0, 0);
  } else if (action == 4) {
    long l, r, t, b;
    frame_extents(wid, &l, &r, &t, &b);
    client_message(wid, "_NET_WM_STATE", 0, atom("_NET_WM_STATE_MAXIMIZED_VERT"), atom("_NET_WM_STATE_MAXIMIZED_HORZ"), 2, 0);
    // Static gravity of 0 plus x|y|w|h flags: position of the frame, size of the client.
    client_message(wid, "_NET_MOVERESIZE_WINDOW", (0xF << 8) | (2 << 12), (long)x, (long)y,
                   (long)(w - l - r), (long)(h - t - b));
  }
  XSync(dpy(), False);
  return 1;
}

void cu_visible_frame(double x, double y, double *ox, double *oy, double *ow, double *oh) {
  if (cu_wayland()) {
    int a = 0, b = 0, cw = 0, ch = 0;
    GVariant *v = ask_shell("WorkArea", g_variant_new("(ii)", (int)x, (int)y));
    if (v) {
      g_variant_get(v, "(iiii)", &a, &b, &cw, &ch);
      g_variant_unref(v);
    }
    *ox = a; *oy = b; *ow = cw; *oh = ch;
    return;
  }
  CuDisplay list[16];
  int n = cu_displays(list, 16), pick = 0;
  for (int i = 0; i < n; i++)
    if (x >= list[i].x && x < list[i].x + list[i].w && y >= list[i].y && y < list[i].y + list[i].h) pick = i;
  double l = list[pick].x, t = list[pick].y, r = l + list[pick].w, b = t + list[pick].h;
  unsigned long count = 0, *area = prop(DefaultRootWindow(dpy()), "_NET_WORKAREA", &count);
  if (area && count >= 4) {
    double al = area[0], at = area[1], ar = al + area[2], ab = at + area[3];
    if (al > l && al < r) l = al;
    if (at > t && at < b) t = at;
    if (ar < r && ar > l) r = ar;
    if (ab < b && ab > t) b = ab;
  }
  if (area) XFree(area);
  *ox = l; *oy = t; *ow = r - l; *oh = b - t;
}

static int spawn_detached(char *const argv[], const char *cwd) {
  posix_spawn_file_actions_t fa;
  posix_spawn_file_actions_init(&fa);
  posix_spawn_file_actions_addopen(&fa, 0, "/dev/null", 0, 0);
  posix_spawn_file_actions_addopen(&fa, 1, "/dev/null", 1, 0);  // never touch the MCP stream
  posix_spawn_file_actions_addopen(&fa, 2, "/dev/null", 1, 0);
  if (cwd && *cwd) posix_spawn_file_actions_addchdir_np(&fa, cwd);
  signal(SIGCHLD, SIG_DFL);
  pid_t pid;
  int rc = posix_spawnp(&pid, argv[0], &fa, NULL, argv, environ);
  posix_spawn_file_actions_destroy(&fa);
  return rc == 0;
}

// A program name is run directly; a file or URL goes to xdg-open. No shell is used.
int cu_launch(const char *target, const char *args, const char *cwd) {
  struct stat st;
  char *argv[64];
  int n = 0;
  int isFile = stat(target, &st) == 0;
  if (strstr(target, "://") || (isFile && (S_ISDIR(st.st_mode) || !(st.st_mode & 0111)))) argv[n++] = "xdg-open";
  argv[n++] = (char *)target;
  char *copy = strdup(args ? args : ""), *save = NULL;
  for (char *a = strtok_r(copy, "\x1f", &save); a && n < 62; a = strtok_r(NULL, "\x1f", &save)) argv[n++] = a;
  argv[n] = NULL;
  int ok = spawn_detached(argv, cwd);
  free(copy);
  return ok;
}

// No popup on Linux: it would appear in the agent's own screenshots, approval code and all.
// The code is printed to the server's error output instead.
void cu_notice(const char *title, const char *body, double seconds) {
  (void)title; (void)body; (void)seconds;
}

// ---- watching the person (emergency stop) -----------------------------------
// XTEST devices carry injected input (ours and other automation's); only real
// devices count as a person.
typedef struct { CuTapFn fn; void *ctx; gint64 beat; int alive; } CuWatch;

static void on_shell_signal(GDBusConnection *c, const gchar *sender, const gchar *path, const gchar *iface,
                            const gchar *signal, GVariant *params, gpointer data) {
  (void)c; (void)sender; (void)path; (void)iface;
  CuWatch *w = data;
  if (strcmp(signal, "Stop") == 0) w->fn(w->ctx, 4, 0, 0, 0, 0, 0);
  else if (strcmp(signal, "Reset") == 0) w->fn(w->ctx, 5, 0, 0, 0, 0, 0);
  else if (strcmp(signal, "Motion") == 0) {
    int dx, dy;
    g_variant_get(params, "(ii)", &dx, &dy);
    w->fn(w->ctx, 3, 0, dx, dy, 0, 0);
  } else if (strcmp(signal, "Beat") == 0) {
    w->beat = g_get_monotonic_time();
    if (!w->alive) { w->alive = 1; w->fn(w->ctx, 7, 0, 0, 0, 0, 0); }
  }
}

static void cu_run_shell_tap(CuTapFn fn, void (*ready)(void *, int), void *ctx, int *stopping) {
  GMainContext *loop = g_main_context_new();
  g_main_context_push_thread_default(loop);
  GDBusConnection *bus = g_bus_get_sync(G_BUS_TYPE_SESSION, NULL, NULL);
  gboolean grabbed = FALSE;
  GVariant *r = ask_shell("StopKeys", NULL);
  if (r) {
    g_variant_get(r, "(b)", &grabbed);
    g_variant_unref(r);
  }
  if (!bus || !grabbed) {
    ready(ctx, 0);
  } else {
    CuWatch w = {fn, ctx, g_get_monotonic_time(), 1};
    // Matching on the sender means only GNOME Shell itself can send these.
    guint sub = g_dbus_connection_signal_subscribe(bus, "org.gnome.Shell", "org.computeruse.Windows", NULL,
        "/org/computeruse/Windows", NULL, G_DBUS_SIGNAL_FLAGS_NONE, on_shell_signal, &w, NULL);
    ready(ctx, 1);
    while (!__atomic_load_n(stopping, __ATOMIC_SEQ_CST)) {
      while (g_main_context_iteration(loop, FALSE)) {}
      // Extension gone (switched off, or the screen locked): nobody can stop us, so stop acting.
      if (w.alive && g_get_monotonic_time() - w.beat > 3 * G_USEC_PER_SEC) { w.alive = 0; fn(ctx, 6, 0, 0, 0, 0, 0); }
      usleep(10000);
    }
    g_dbus_connection_signal_unsubscribe(bus, sub);
  }
  if (bus) g_object_unref(bus);
  g_main_context_pop_thread_default(loop);
  g_main_context_unref(loop);
}

void cu_run_tap(CuTapFn fn, void (*ready)(void *, int), void *ctx, int *stopping) {
  if (cu_wayland()) {  // XWayland would show only some of the person's keys
    cu_run_shell_tap(fn, ready, ctx, stopping);
    return;
  }
  Display *d = XOpenDisplay(NULL);
  int op, ev, err, major = 2, minor = 1;
  if (!d || !XQueryExtension(d, "XInputExtension", &op, &ev, &err) || XIQueryVersion(d, &major, &minor) != Success ||
      !cu_permission(3, 0)) {
    ready(ctx, 0);
    if (d) XCloseDisplay(d);
    return;
  }
  unsigned char bits[XIMaskLen(XI_LASTEVENT)] = {0};
  XISetMask(bits, XI_RawKeyPress);
  XISetMask(bits, XI_RawKeyRelease);
  XISetMask(bits, XI_RawMotion);
  XIEventMask mask = {XIAllMasterDevices, sizeof bits, bits};
  XISelectEvents(d, DefaultRootWindow(d), &mask, 1);
  XFlush(d);
  int synthetic[64] = {0}, ndev = 0;
  XIDeviceInfo *devs = XIQueryDevice(d, XIAllDevices, &ndev);
  for (int i = 0; i < ndev; i++)
    if (devs[i].deviceid < 64) synthetic[devs[i].deviceid] = strstr(devs[i].name, "XTEST") != NULL;
  XIFreeDeviceInfo(devs);
  ready(ctx, 1);
  while (!__atomic_load_n(stopping, __ATOMIC_SEQ_CST)) {
    if (!XPending(d)) {
      struct pollfd pfd = {ConnectionNumber(d), POLLIN, 0};
      poll(&pfd, 1, 100);
      continue;
    }
    XEvent e;
    XNextEvent(d, &e);
    if (e.xcookie.type != GenericEvent || e.xcookie.extension != op || !XGetEventData(d, &e.xcookie)) continue;
    XIRawEvent *raw = e.xcookie.data;
    int fake = raw->sourceid < 64 && synthetic[raw->sourceid];
#ifdef CU_TEST_XTEST_IS_HUMAN  // test builds only: there is no real hardware in a VM
    fake = 0;
#endif
    if (!fake) {
      if (e.xcookie.evtype == XI_RawMotion) {
        double v[2] = {0, 0};
        const double *val = raw->raw_values;
        for (int i = 0, k = 0; i < raw->valuators.mask_len * 8; i++)
          if (XIMaskIsSet(raw->valuators.mask, i)) {
            if (i < 2) v[i] = val[k];
            k++;
          }
        fn(ctx, 3, 0, (int)v[0], (int)v[1], 0, 0);
      } else {
        KeySym *map;
        int per = 0;
        map = XGetKeyboardMapping(d, raw->detail, 1, &per);
        KeySym ks = per > 0 ? map[0] : NoSymbol;
        XFree(map);
        fn(ctx, e.xcookie.evtype == XI_RawKeyPress ? 1 : 2, (int)ks, 0, 0, 0, 0);
      }
    }
    XFreeEventData(d, &e.xcookie);
  }
  XCloseDisplay(d);
}

// ---- accessibility (AT-SPI), reported with the same role names as macOS ------
typedef struct { int64_t id; GPtrArray *refs; int ox, oy; } Snap;
static Snap gSnaps[16];
static int64_t gNext = 1;
static int gOriginX, gOriginY;  // added to window-relative positions on Wayland

static void cu_atspi(void) {
  static gsize once;
  if (g_once_init_enter(&once)) {
    atspi_init();
    atspi_set_timeout(1500, 3000);
    g_once_init_leave(&once, 1);
  }
}

static const char *ax_role(AtspiRole r) {
  switch (r) {
    case ATSPI_ROLE_PUSH_BUTTON: case ATSPI_ROLE_TOGGLE_BUTTON: return "AXButton";
    case ATSPI_ROLE_ENTRY: case ATSPI_ROLE_PASSWORD_TEXT: return "AXTextField";
    case ATSPI_ROLE_TEXT: case ATSPI_ROLE_TERMINAL: return "AXTextArea";
    case ATSPI_ROLE_CHECK_BOX: return "AXCheckBox";
    case ATSPI_ROLE_RADIO_BUTTON: return "AXRadioButton";
    case ATSPI_ROLE_COMBO_BOX: return "AXComboBox";
    case ATSPI_ROLE_MENU: return "AXMenu";
    case ATSPI_ROLE_MENU_BAR: return "AXMenuBar";
    case ATSPI_ROLE_MENU_ITEM: case ATSPI_ROLE_CHECK_MENU_ITEM: case ATSPI_ROLE_RADIO_MENU_ITEM: return "AXMenuItem";
    case ATSPI_ROLE_LINK: return "AXLink";
    case ATSPI_ROLE_LIST_ITEM: case ATSPI_ROLE_TREE_ITEM: return "AXRow";
    case ATSPI_ROLE_TABLE_CELL: return "AXCell";
    case ATSPI_ROLE_SLIDER: return "AXSlider";
    case ATSPI_ROLE_SPIN_BUTTON: return "AXIncrementor";
    case ATSPI_ROLE_LABEL: case ATSPI_ROLE_HEADING: case ATSPI_ROLE_STATIC: return "AXStaticText";
    case ATSPI_ROLE_SCROLL_PANE: return "AXScrollArea";
    case ATSPI_ROLE_DOCUMENT_WEB: case ATSPI_ROLE_DOCUMENT_FRAME: return "AXWebArea";
    case ATSPI_ROLE_DIALOG: case ATSPI_ROLE_ALERT: case ATSPI_ROLE_FILE_CHOOSER: return "AXSheet";
    case ATSPI_ROLE_FRAME: case ATSPI_ROLE_WINDOW: return "AXWindow";
    case ATSPI_ROLE_PAGE_TAB: return "AXRadioButton";
    case ATSPI_ROLE_PAGE_TAB_LIST: return "AXTabGroup";
    case ATSPI_ROLE_TOOL_BAR: return "AXToolbar";
    case ATSPI_ROLE_IMAGE: case ATSPI_ROLE_ICON: return "AXImage";
    default: return "AXGroup";
  }
}

static void put_node(Buf *b, AtspiAccessible *el, int depth) {
  AtspiRole role = atspi_accessible_get_role(el, NULL);
  AtspiStateSet *st = atspi_accessible_get_state_set(el);
  int password = role == ATSPI_ROLE_PASSWORD_TEXT;
  int checkable = role == ATSPI_ROLE_CHECK_BOX;
  int chosen = role == ATSPI_ROLE_RADIO_BUTTON;
  char *name = atspi_accessible_get_name(el, NULL);
  if (!name || !*name) { g_free(name); name = atspi_accessible_get_description(el, NULL); }
  char *value = NULL;
  if (checkable || chosen) {
    value = g_strdup(atspi_state_set_contains(st, ATSPI_STATE_CHECKED) ? "1" : "0");
  } else if (!password) {
    AtspiText *text = atspi_accessible_get_text_iface(el);
    if (text) {
      int len = atspi_text_get_character_count(text, NULL);
      value = atspi_text_get_text(text, 0, len > 4000 ? 4000 : len, NULL);
      g_object_unref(text);
    }
  }
  AtspiRect r = {0, 0, 0, 0};
  AtspiComponent *comp = atspi_accessible_get_component_iface(el);
  if (comp) {
    AtspiRect *got = atspi_component_get_extents(comp, cu_wayland() ? ATSPI_COORD_TYPE_WINDOW : ATSPI_COORD_TYPE_SCREEN, NULL);
    if (got) {
      r = *got;
      g_free(got);
      if (cu_wayland()) { r.x += gOriginX; r.y += gOriginY; }
    }
    g_object_unref(comp);
  }
  put(b, "{\"role\":");
  put_str(b, ax_role(role));
  put(b, ",\"subrole\":");
  put_str(b, password ? "AXSecureTextField" : role == ATSPI_ROLE_PAGE_TAB ? "AXTabButton" : "");
  put(b, ",\"name\":");
  put_str(b, name);
  put(b, ",\"value\":");
  put_str(b, value);
  put(b, ",\"id\":\"\",\"help\":\"\"");
  put_num(b, "depth", depth);
  put(b, password ? ",\"password\":true" : ",\"password\":false");
  put(b, atspi_state_set_contains(st, ATSPI_STATE_SENSITIVE) || atspi_state_set_contains(st, ATSPI_STATE_ENABLED)
             ? ",\"enabled\":true" : ",\"enabled\":false");
  put(b, atspi_state_set_contains(st, ATSPI_STATE_FOCUSED) ? ",\"focused\":true" : ",\"focused\":false");
  if (atspi_state_set_contains(st, ATSPI_STATE_SELECTABLE))
    put(b, atspi_state_set_contains(st, ATSPI_STATE_SELECTED) ? ",\"selected\":true" : ",\"selected\":false");
  else put(b, ",\"selected\":null");
  if (atspi_state_set_contains(st, ATSPI_STATE_EXPANDABLE))
    put(b, atspi_state_set_contains(st, ATSPI_STATE_EXPANDED) ? ",\"expanded\":true" : ",\"expanded\":false");
  else put(b, ",\"expanded\":null");
  put_num(b, "x", r.x);
  put_num(b, "y", r.y);
  put_num(b, "w", r.width);
  put_num(b, "h", r.height);
  put(b, "}");
  g_free(name);
  g_free(value);
  g_object_unref(st);
}

static void walk(Buf *b, AtspiAccessible *el, int depth, int maxDepth, int maxVisit, GPtrArray *refs) {
  if ((int)refs->len >= maxVisit || depth > maxDepth) return;
  if (refs->len) put(b, ",");
  put_node(b, el, depth);
  g_ptr_array_add(refs, g_object_ref(el));
  int n = atspi_accessible_get_child_count(el, NULL);
  for (int i = 0; i < n && i < 500; i++) {
    AtspiAccessible *k = atspi_accessible_get_child_at_index(el, i, NULL);
    if (k) {
      walk(b, k, depth + 1, maxDepth, maxVisit, refs);
      g_object_unref(k);
    }
  }
}

static char *x_title(Window w) {
  char *t = prop(w, "_NET_WM_NAME", NULL);
  return t ? t : prop(w, "WM_NAME", NULL);
}

static AtspiAccessible *find_window(int pid, const char *title) {
  AtspiAccessible *desk = atspi_get_desktop(0), *fallback = NULL, *exact = NULL;
  if (!desk) return NULL;
  int apps = atspi_accessible_get_child_count(desk, NULL);
  for (int i = 0; i < apps && !exact; i++) {
    AtspiAccessible *app = atspi_accessible_get_child_at_index(desk, i, NULL);
    if (!app) continue;
    if ((int)atspi_accessible_get_process_id(app, NULL) == pid) {
      int wins = atspi_accessible_get_child_count(app, NULL);
      for (int k = 0; k < wins && !exact; k++) {
        AtspiAccessible *w = atspi_accessible_get_child_at_index(app, k, NULL);
        if (!w) continue;
        char *name = atspi_accessible_get_name(w, NULL);
        if (title && name && strcmp(name, title) == 0) exact = g_object_ref(w);
        else if (!fallback) fallback = g_object_ref(w);
        g_free(name);
        g_object_unref(w);
      }
    }
    g_object_unref(app);
  }
  g_object_unref(desk);
  if (exact) {
    if (fallback) g_object_unref(fallback);
    return exact;
  }
  return fallback;
}

char *cu_ax_snapshot(int pid, uint32_t wid, int maxDepth, int maxVisit) {
  char *title = NULL;
  gOriginX = gOriginY = 0;
  if (cu_wayland()) {
    GVariant *info = ask_shell("Info", g_variant_new("(t)", (guint64)wid));
    if (!info) return NULL;
    g_variant_get(info, "(sii)", &title, &gOriginX, &gOriginY);
    g_variant_unref(info);
  } else {
    if (!dpy()) return NULL;
    title = x_title(wid);
  }
  cu_atspi();
  AtspiAccessible *win = find_window(pid, title);
  if (!win) { free(title); return NULL; }
  Snap *slot = &gSnaps[gNext % 16];
  if (slot->refs) g_ptr_array_unref(slot->refs);
  slot->refs = g_ptr_array_new_with_free_func(g_object_unref);
  slot->id = gNext++;
  slot->ox = gOriginX;
  slot->oy = gOriginY;
  Buf nodes = {0};
  put(&nodes, "");
  walk(&nodes, win, 0, maxDepth, maxVisit, slot->refs);
  Buf out = {0};
  char head[64];
  snprintf(head, sizeof head, "{\"snap\":%lld,\"title\":", (long long)slot->id);
  put(&out, head);
  put_str(&out, title);
  put(&out, (int)slot->refs->len >= maxVisit ? ",\"truncated\":true,\"nodes\":[" : ",\"truncated\":false,\"nodes\":[");
  put(&out, nodes.p);
  put(&out, "]}");
  free(nodes.p);
  g_object_unref(win);
  free(title);  // XFree is free
  return out.p;
}

static AtspiAccessible *ref(int64_t snap, int index) {
  Snap *s = &gSnaps[snap % 16];
  if (s->id != snap || !s->refs || index < 0 || index >= (int)s->refs->len) return NULL;
  return g_ptr_array_index(s->refs, index);
}

void cu_ax_release(int64_t snap) {
  Snap *s = &gSnaps[snap % 16];
  if (s->id == snap && s->refs) {
    g_ptr_array_unref(s->refs);
    s->refs = NULL;
  }
}

char *cu_ax_info(int64_t snap, int index) {
  AtspiAccessible *el = ref(snap, index);
  Buf b = {0};
  if (el) {
    atspi_accessible_clear_cache(el);
    AtspiStateSet *st = atspi_accessible_get_state_set(el);
    int dead = atspi_state_set_contains(st, ATSPI_STATE_DEFUNCT) ||
               atspi_accessible_get_role(el, NULL) == ATSPI_ROLE_INVALID;
    g_object_unref(st);
    if (!dead) {
  gOriginX = gSnaps[snap % 16].ox;
  gOriginY = gSnaps[snap % 16].oy;
      put_node(&b, el, 0);
      return b.p;
    }
  }
  put(&b, "{\"gone\":true}");
  return b.p;
}

int cu_ax_perform(int64_t snap, int index, const char *action) {
  AtspiAccessible *el = ref(snap, index);
  if (!el) return 0;
  int ok = 0;
  if (strcmp(action, "AXScrollToVisible") == 0) {
    AtspiComponent *c = atspi_accessible_get_component_iface(el);
    if (c) {
      ok = atspi_component_scroll_to(c, ATSPI_SCROLL_ANYWHERE, NULL);
      g_object_unref(c);
    }
  } else if (strcmp(action, "AXPress") == 0) {
    AtspiAction *a = atspi_accessible_get_action_iface(el);
    if (a) {
      if (atspi_action_get_n_actions(a, NULL) > 0) ok = atspi_action_do_action(a, 0, NULL);
      g_object_unref(a);
    }
  }
  return ok;
}

int cu_ax_set_string(int64_t snap, int index, const char *attr, const char *value) {
  (void)attr;
  AtspiAccessible *el = ref(snap, index);
  AtspiEditableText *t = el ? atspi_accessible_get_editable_text_iface(el) : NULL;
  if (!t) return 0;
  int ok = atspi_editable_text_set_text_contents(t, value, NULL);
  g_object_unref(t);
  return ok;
}

int cu_ax_set_bool(int64_t snap, int index, const char *attr, int value) {
  AtspiAccessible *el = ref(snap, index);
  if (!el || !value) return 0;
  int ok = 0;
  if (strcmp(attr, "AXFocused") == 0) {
    AtspiComponent *c = atspi_accessible_get_component_iface(el);
    if (c) {
      ok = atspi_component_grab_focus(c, NULL);
      g_object_unref(c);
    }
  } else if (strcmp(attr, "AXSelected") == 0) {
    AtspiAccessible *parent = atspi_accessible_get_parent(el, NULL);
    AtspiSelection *s = parent ? atspi_accessible_get_selection_iface(parent) : NULL;
    if (s) {
      ok = atspi_selection_select_child(s, atspi_accessible_get_index_in_parent(el, NULL), NULL);
      g_object_unref(s);
    }
    if (parent) g_object_unref(parent);
  }
  return ok;
}

double cu_ax_scroll(int64_t snap, int index, int axis, double value) {
  (void)snap; (void)index; (void)axis; (void)value;
  return -1;  // no scroll-bar access; the scroll tool covers this
}
