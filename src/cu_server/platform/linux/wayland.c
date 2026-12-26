// GNOME Wayland screenshots and input, through the desktop portal (which asks the person
// first) and PipeWire. Nothing here ever answers that dialog.
#define _GNU_SOURCE
#include <gio/gio.h>
#include <gio/gunixfdlist.h>
#include <pipewire/pipewire.h>
#include <poll.h>
#include <spa/param/video/format-utils.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#define PORTAL "org.freedesktop.portal.Desktop"
#define PATH "/org/freedesktop/portal/desktop"
#define REMOTE "org.freedesktop.portal.RemoteDesktop"
#define CAST "org.freedesktop.portal.ScreenCast"
#define CLIP "org.freedesktop.portal.Clipboard"
#define MAX_STREAMS 8

typedef struct {
  uint32_t node;
  int x, y, w, h;  // where the monitor is, in the desktop's logical pixels
  struct pw_stream *stream;
  struct spa_hook hook;
  struct spa_video_info_raw format;
  uint8_t *frame;  // newest picture, BGRA
  int fw, fh;
} Stream;

static GMutex gLock;
static GDBusConnection *gBus;
static GMainContext *gCtx;
static char *gSession;
static int gState;  // 0 none, 1 waiting for the person, 2 ready
static GVariant *gReply;
static guint32 gReplyCode;
static int gReplied, gToken;
static Stream gStreams[MAX_STREAMS];
static int gCount;
static struct pw_thread_loop *gLoop;
static struct pw_context *gContext;
static struct pw_core *gCore;
static GMutex gClipLock;
static char *gClipText;  // what we offer while we own the clipboard
static gboolean gClipOn;

// ---- the saved permission token -----------------------------------------------
static char *token_path(void) {
  return g_build_filename(g_get_user_state_dir(), "computer-use-nim", "portal-token", NULL);
}

static char *load_token(void) {
  char *path = token_path(), *text = NULL;
  g_file_get_contents(path, &text, NULL, NULL);
  g_free(path);
  if (text) g_strstrip(text);
  return text;
}

static void save_token(const char *token) {
  char *path = token_path(), *dir = g_path_get_dirname(path);
  g_mkdir_with_parents(dir, 0700);
  g_file_set_contents_full(path, token, -1, G_FILE_SET_CONTENTS_CONSISTENT, 0600, NULL);
  g_free(dir);
  g_free(path);
}

// ---- portal requests -------------------------------------------------------
static void on_response(GDBusConnection *c, const gchar *sender, const gchar *path, const gchar *iface,
                        const gchar *signal, GVariant *params, gpointer token) {
  (void)c; (void)sender; (void)iface; (void)signal;
  if (!g_str_has_suffix(path, (const char *)token)) return;
  if (g_getenv("CU_DEBUG_PORTAL")) {
    gchar *text = g_variant_print(params, FALSE);
    fprintf(stderr, "portal %s: %s\n", (const char *)token, text);
    g_free(text);
  }
  if (gReply) g_variant_unref(gReply);
  g_variant_get(params, "(u@a{sv})", &gReplyCode, &gReply);
  gReplied = 1;
}

static void on_closed(GDBusConnection *c, const gchar *sender, const gchar *path, const gchar *iface,
                      const gchar *signal, GVariant *params, gpointer data) {
  (void)c; (void)sender; (void)path; (void)iface; (void)signal; (void)params; (void)data;
  gState = 0;  // the person stopped the sharing
}

static void options(GVariantBuilder *b, char *token, size_t len) {
  g_variant_builder_init(b, G_VARIANT_TYPE("a{sv}"));
  snprintf(token, len, "cu%d_%d", (int)getpid(), ++gToken);
  g_variant_builder_add(b, "{sv}", "handle_token", g_variant_new_string(token));
}

static void listen_for(const char *token) {
  gReplied = 0;
  g_dbus_connection_signal_subscribe(gBus, PORTAL, "org.freedesktop.portal.Request", "Response", NULL, NULL,
      G_DBUS_SIGNAL_FLAGS_NONE, on_response, g_strdup(token), g_free);
}

static int wait_reply(int seconds) {
  gint64 end = g_get_monotonic_time() + seconds * G_USEC_PER_SEC;
  while (!gReplied && g_get_monotonic_time() < end) {
    if (!g_main_context_iteration(gCtx, FALSE)) g_usleep(10000);
  }
  return gReplied;
}

static int call(const char *iface, const char *method, GVariant *args, char *err, int errLen) {
  GError *e = NULL;
  GVariant *r = g_dbus_connection_call_sync(gBus, PORTAL, PATH, iface, method, args, NULL,
      G_DBUS_CALL_FLAGS_NONE, 5000, NULL, &e);
  if (!r) {
    snprintf(err, errLen, "%s failed: %s", method, e ? e->message : "no answer");
    g_clear_error(&e);
    return 0;
  }
  g_variant_unref(r);
  return 1;
}

static int step(const char *iface, const char *method, GVariant *args, const char *token, char *err, int errLen) {
  listen_for(token);
  if (!call(iface, method, args, err, errLen)) return 0;
  if (!wait_reply(10) || gReplyCode != 0) {
    snprintf(err, errLen, "the desktop refused %s", method);
    return 0;
  }
  return 1;
}

// ---- PipeWire ----------------------------------------------------------------
static void on_param(void *data, uint32_t id, const struct spa_pod *param) {
  Stream *s = data;
  if (!param || id != SPA_PARAM_Format) return;
  if (spa_format_video_raw_parse(param, &s->format) < 0) return;
  uint8_t buf[256];
  struct spa_pod_builder b = SPA_POD_BUILDER_INIT(buf, sizeof buf);
  const struct spa_pod *p = spa_pod_builder_add_object(&b, SPA_TYPE_OBJECT_ParamBuffers, SPA_PARAM_Buffers,
      SPA_PARAM_BUFFERS_dataType, SPA_POD_Int((1 << SPA_DATA_MemPtr) | (1 << SPA_DATA_MemFd)));
  pw_stream_update_params(s->stream, &p, 1);
}

static void on_process(void *data) {
  Stream *s = data;
  struct pw_buffer *b = pw_stream_dequeue_buffer(s->stream);
  if (!b) return;
  struct spa_data *d = &b->buffer->datas[0];
  int w = s->format.size.width, h = s->format.size.height;
  if (d->data && d->chunk->size > 0 && w > 0 && h > 0) {
    int stride = d->chunk->stride ? d->chunk->stride : w * 4;
    int swap = s->format.format == SPA_VIDEO_FORMAT_RGBx || s->format.format == SPA_VIDEO_FORMAT_RGBA;
    if (w != s->fw || h != s->fh) {
      s->frame = realloc(s->frame, (size_t)w * h * 4);
      s->fw = w;
      s->fh = h;
    }
    const uint8_t *src = (const uint8_t *)d->data + d->chunk->offset;
    for (int row = 0; row < h; row++) {
      uint8_t *out = s->frame + (size_t)row * w * 4;
      memcpy(out, src + (size_t)row * stride, (size_t)w * 4);
      for (int c = 0; c < w; c++) {
        if (swap) { uint8_t t = out[c * 4]; out[c * 4] = out[c * 4 + 2]; out[c * 4 + 2] = t; }
        out[c * 4 + 3] = 255;
      }
    }
  }
  pw_stream_queue_buffer(s->stream, b);
}

static const struct pw_stream_events gEvents = {
  PW_VERSION_STREAM_EVENTS, .param_changed = on_param, .process = on_process };

static int start_streams(int fd, char *err, int errLen) {
  if (!gLoop) {
    pw_init(NULL, NULL);
    gLoop = pw_thread_loop_new("computer-use", NULL);
    gContext = pw_context_new(pw_thread_loop_get_loop(gLoop), NULL, 0);
    pw_thread_loop_start(gLoop);
  }
  pw_thread_loop_lock(gLoop);
  gCore = pw_context_connect_fd(gContext, fd, NULL, 0);
  if (!gCore) {
    pw_thread_loop_unlock(gLoop);
    snprintf(err, errLen, "could not connect to PipeWire");
    return 0;
  }
  for (int i = 0; i < gCount; i++) {
    Stream *s = &gStreams[i];
    s->stream = pw_stream_new(gCore, "computer-use", pw_properties_new(PW_KEY_MEDIA_TYPE, "Video",
        PW_KEY_MEDIA_CATEGORY, "Capture", PW_KEY_MEDIA_ROLE, "Screen", NULL));
    pw_stream_add_listener(s->stream, &s->hook, &gEvents, s);
    uint8_t buf[1024];
    struct spa_pod_builder b = SPA_POD_BUILDER_INIT(buf, sizeof buf);
    const struct spa_pod *p = spa_pod_builder_add_object(&b, SPA_TYPE_OBJECT_Format, SPA_PARAM_EnumFormat,
        SPA_FORMAT_mediaType, SPA_POD_Id(SPA_MEDIA_TYPE_video),
        SPA_FORMAT_mediaSubtype, SPA_POD_Id(SPA_MEDIA_SUBTYPE_raw),
        SPA_FORMAT_VIDEO_format, SPA_POD_CHOICE_ENUM_Id(5, SPA_VIDEO_FORMAT_BGRx, SPA_VIDEO_FORMAT_BGRx,
            SPA_VIDEO_FORMAT_BGRA, SPA_VIDEO_FORMAT_RGBx, SPA_VIDEO_FORMAT_RGBA),
        SPA_FORMAT_VIDEO_size, SPA_POD_CHOICE_RANGE_Rectangle(&SPA_RECTANGLE(1280, 800),
            &SPA_RECTANGLE(1, 1), &SPA_RECTANGLE(16384, 16384)),
        SPA_FORMAT_VIDEO_framerate, SPA_POD_CHOICE_RANGE_Fraction(&SPA_FRACTION(30, 1),
            &SPA_FRACTION(0, 1), &SPA_FRACTION(120, 1)));
    pw_stream_connect(s->stream, PW_DIRECTION_INPUT, s->node,
                      PW_STREAM_FLAG_AUTOCONNECT | PW_STREAM_FLAG_MAP_BUFFERS, &p, 1);
  }
  pw_thread_loop_unlock(gLoop);
  return 1;
}

static void stop_streams(void) {
  if (!gLoop) return;
  pw_thread_loop_lock(gLoop);
  for (int i = 0; i < gCount; i++) {
    if (gStreams[i].stream) pw_stream_destroy(gStreams[i].stream);
    free(gStreams[i].frame);
  }
  if (gCore) pw_core_disconnect(gCore);
  gCore = NULL;
  gCount = 0;
  memset(gStreams, 0, sizeof gStreams);
  pw_thread_loop_unlock(gLoop);
}

// ---- clipboard ------------------------------------------------------------------
// Another program asks for what we put on the clipboard. This can happen at any time,
// so it is answered from its own thread.
static void on_transfer(GDBusConnection *c, const gchar *sender, const gchar *path, const gchar *iface,
                        const gchar *signal, GVariant *params, gpointer data) {
  (void)c; (void)sender; (void)path; (void)iface; (void)signal; (void)data;
  const char *session, *mime;
  guint32 serial;
  g_variant_get(params, "(&o&su)", &session, &mime, &serial);
  if (!gSession || strcmp(session, gSession) != 0) return;
  GUnixFDList *fds = NULL;
  GVariant *r = g_dbus_connection_call_with_unix_fd_list_sync(gBus, PORTAL, PATH, CLIP, "SelectionWrite",
      g_variant_new("(ou)", session, serial), G_VARIANT_TYPE("(h)"), G_DBUS_CALL_FLAGS_NONE, 3000,
      NULL, &fds, NULL, NULL);
  gboolean ok = FALSE;
  if (r) {
    gint32 index;
    g_variant_get(r, "(h)", &index);
    int fd = g_unix_fd_list_get(fds, index, NULL);
    g_mutex_lock(&gClipLock);
    const char *text = gClipText ? gClipText : "";
    size_t left = strlen(text);
    while (left > 0) {
      ssize_t n = write(fd, text, left);
      if (n <= 0) break;
      text += n;
      left -= n;
    }
    ok = left == 0;
    g_mutex_unlock(&gClipLock);
    close(fd);
    g_variant_unref(r);
    g_object_unref(fds);
  }
  GVariant *done = g_dbus_connection_call_sync(gBus, PORTAL, PATH, CLIP, "SelectionWriteDone",
      g_variant_new("(oub)", session, serial, ok), NULL, G_DBUS_CALL_FLAGS_NONE, 3000, NULL, NULL);
  if (done) g_variant_unref(done);
}

static gpointer clip_thread(gpointer data) {
  (void)data;
  GMainContext *ctx = g_main_context_new();
  g_main_context_push_thread_default(ctx);
  g_dbus_connection_signal_subscribe(gBus, PORTAL, CLIP, "SelectionTransfer", PATH, NULL,
      G_DBUS_SIGNAL_FLAGS_NONE, on_transfer, NULL, NULL);
  g_main_loop_run(g_main_loop_new(ctx, FALSE));
  return NULL;
}

// The clipboard's text, or NULL if it holds none. Free with free().
static char *clip_read(void) {
  const char *mimes[] = {"text/plain;charset=utf-8", "text/plain", "UTF8_STRING"};
  for (int i = 0; i < 3; i++) {
    GUnixFDList *fds = NULL;
    GVariant *r = g_dbus_connection_call_with_unix_fd_list_sync(gBus, PORTAL, PATH, CLIP, "SelectionRead",
        g_variant_new("(os)", gSession, mimes[i]), G_VARIANT_TYPE("(h)"), G_DBUS_CALL_FLAGS_NONE, 3000,
        NULL, &fds, NULL, NULL);
    if (!r) continue;
    gint32 index;
    g_variant_get(r, "(h)", &index);
    int fd = g_unix_fd_list_get(fds, index, NULL);
    g_variant_unref(r);
    g_object_unref(fds);
    size_t len = 0, cap = 4096;
    char *out = malloc(cap);
    struct pollfd p = {fd, POLLIN, 0};
    while (poll(&p, 1, 2000) > 0) {
      ssize_t n = read(fd, out + len, cap - len - 1);
      if (n <= 0) break;
      len += n;
      if (cap - len < 1024) out = realloc(out, cap *= 2);
    }
    close(fd);
    out[len] = 0;
    if (len) return out;
    free(out);
  }
  return NULL;
}

static int clip_offer(const char *text) {
  g_mutex_lock(&gClipLock);
  g_free(gClipText);
  gClipText = g_strdup(text);
  g_mutex_unlock(&gClipLock);
  const char *mimes[] = {"text/plain;charset=utf-8", "text/plain", "UTF8_STRING", NULL};
  GVariantBuilder b;
  g_variant_builder_init(&b, G_VARIANT_TYPE("a{sv}"));
  g_variant_builder_add(&b, "{sv}", "mime_types", g_variant_new_strv(mimes, -1));
  GVariant *r = g_dbus_connection_call_sync(gBus, PORTAL, PATH, CLIP, "SetSelection",
      g_variant_new("(oa{sv})", gSession, &b), NULL, G_DBUS_CALL_FLAGS_NONE, 3000, NULL, NULL);
  if (r) g_variant_unref(r);
  return r != NULL;
}

// ---- the session ---------------------------------------------------------------
static void warm_up(void);

static int finish_start(char *err, int errLen) {
  if (gReplyCode != 0) {
    gState = 0;
    snprintf(err, errLen, "the screen sharing request was declined");
    return 0;
  }
  const char *token = NULL;
  if (g_variant_lookup(gReply, "restore_token", "&s", &token)) save_token(token);
  guint32 devices = 0;
  g_variant_lookup(gReply, "devices", "u", &devices);
  GVariantIter *it = NULL;
  if (!g_variant_lookup(gReply, "streams", "a(ua{sv})", &it)) {
    gState = 0;
    snprintf(err, errLen, "no screen was shared");
    return 0;
  }
  guint32 node;
  GVariant *props;
  while (gCount < MAX_STREAMS && g_variant_iter_next(it, "(u@a{sv})", &node, &props)) {
    Stream *s = &gStreams[gCount++];
    s->node = node;
    g_variant_lookup(props, "position", "(ii)", &s->x, &s->y);
    g_variant_lookup(props, "size", "(ii)", &s->w, &s->h);
    g_variant_unref(props);
  }
  g_variant_iter_free(it);
  if ((devices & 3) != 3) {
    gState = 0;
    stop_streams();
    snprintf(err, errLen, "keyboard and pointer control were not allowed (turn on remote interaction in the dialog)");
    return 0;
  }
  GUnixFDList *fds = NULL;
  GError *e = NULL;
  GVariant *r = g_dbus_connection_call_with_unix_fd_list_sync(gBus, PORTAL, PATH, CAST, "OpenPipeWireRemote",
      g_variant_new("(oa{sv})", gSession, NULL), G_VARIANT_TYPE("(h)"), G_DBUS_CALL_FLAGS_NONE, 5000,
      NULL, &fds, NULL, &e);
  if (!r) {
    gState = 0;
    snprintf(err, errLen, "OpenPipeWireRemote failed: %s", e->message);
    g_clear_error(&e);
    return 0;
  }
  gint32 index;
  g_variant_get(r, "(h)", &index);
  int fd = g_unix_fd_list_get(fds, index, NULL);
  g_variant_unref(r);
  g_object_unref(fds);
  if (!start_streams(fd, err, errLen)) {
    gState = 0;
    return 0;
  }
  gClipOn = FALSE;
  g_variant_lookup(gReply, "clipboard_enabled", "b", &gClipOn);
  gState = 2;
  warm_up();
  return 1;
}

static int ensure_locked(char *err, int errLen) {
  if (!gBus) {
    gCtx = g_main_context_new();
    g_main_context_push_thread_default(gCtx);
    GError *e = NULL;
    char *address = g_dbus_address_get_for_bus_sync(G_BUS_TYPE_SESSION, NULL, &e);
    if (address)
      gBus = g_dbus_connection_new_for_address_sync(address,
          G_DBUS_CONNECTION_FLAGS_AUTHENTICATION_CLIENT | G_DBUS_CONNECTION_FLAGS_MESSAGE_BUS_CONNECTION,
          NULL, NULL, &e);
    g_free(address);
    g_main_context_pop_thread_default(gCtx);
    if (!gBus) {
      snprintf(err, errLen, "no session bus: %s", e ? e->message : "?");
      g_clear_error(&e);
      return 0;
    }
  }
  g_main_context_push_thread_default(gCtx);
  int ok = 0;
  while (g_main_context_iteration(gCtx, FALSE)) {}
  if (gState == 2) ok = 1;
  else if (gState == 0) {
    stop_streams();
    g_free(gSession);
    gSession = NULL;
    GVariantBuilder b;
    char token[64];
    options(&b, token, sizeof token);
    g_variant_builder_add(&b, "{sv}", "session_handle_token", g_variant_new_string(token));
    if (step(REMOTE, "CreateSession", g_variant_new("(a{sv})", &b), token, err, errLen)) {
      const char *handle = NULL;
      g_variant_lookup(gReply, "session_handle", "&s", &handle);
      gSession = g_strdup(handle);
      g_dbus_connection_signal_subscribe(gBus, PORTAL, "org.freedesktop.portal.Session", "Closed", gSession,
          NULL, G_DBUS_SIGNAL_FLAGS_NONE, on_closed, NULL, NULL);
      options(&b, token, sizeof token);
      g_variant_builder_add(&b, "{sv}", "types", g_variant_new_uint32(3));  // keyboard and pointer
      g_variant_builder_add(&b, "{sv}", "persist_mode", g_variant_new_uint32(2));
      char *saved = load_token();
      if (saved && *saved) g_variant_builder_add(&b, "{sv}", "restore_token", g_variant_new_string(saved));
      g_free(saved);
      static GThread *clip;
      if (!clip) clip = g_thread_new("clipboard", clip_thread, NULL);
      if (step(REMOTE, "SelectDevices", g_variant_new("(oa{sv})", gSession, &b), token, err, errLen)) {
        options(&b, token, sizeof token);
        g_variant_builder_add(&b, "{sv}", "types", g_variant_new_uint32(1));  // monitors
        g_variant_builder_add(&b, "{sv}", "multiple", g_variant_new_boolean(TRUE));
        if (step(CAST, "SelectSources", g_variant_new("(oa{sv})", gSession, &b), token, err, errLen)) {
          // Ask for the clipboard too; without it everything else still works.
          GVariantBuilder none_;
          g_variant_builder_init(&none_, G_VARIANT_TYPE("a{sv}"));
          char ignored[200];
          if (!call(CLIP, "RequestClipboard", g_variant_new("(oa{sv})", gSession, &none_), ignored, sizeof ignored))
            fprintf(stderr, "%s\n", ignored);
          options(&b, token, sizeof token);
          listen_for(token);
          if (call(REMOTE, "Start", g_variant_new("(osa{sv})", gSession, "", &b), err, errLen)) gState = 1;
        }
      }
    }
  }
  if (gState == 1) {
    if (g_getenv("CU_DEBUG_PORTAL")) fprintf(stderr, "portal: waiting for the answer to cu%d_%d\n", (int)getpid(), gToken);
    if (wait_reply(45)) ok = finish_start(err, errLen);
    else snprintf(err, errLen, "waiting for you to approve the screen sharing dialog on this computer; then try again");
  }
  g_main_context_pop_thread_default(gCtx);
  return ok;
}

int cu_wl_ready(char *err, int errLen) {
  g_mutex_lock(&gLock);
  int ok = ensure_locked(err, errLen);
  g_mutex_unlock(&gLock);
  return ok;
}

// x,y,w,h in logical desktop pixels; out receives wPx*hPx BGRA.
int cu_wl_capture(double x, double y, double w, double h, int wPx, int hPx, uint8_t *out, char *err, int errLen) {
  if (!cu_wl_ready(err, errLen)) return 1;
  for (int tries = 0; tries < 200; tries++) {
    pw_thread_loop_lock(gLoop);
    for (int i = 0; i < gCount; i++) {
      Stream *s = &gStreams[i];
      if (!s->frame || x + w / 2 < s->x || x + w / 2 >= s->x + s->w || y + h / 2 < s->y || y + h / 2 >= s->y + s->h)
        continue;
      double sx = (double)s->fw / s->w, sy = (double)s->fh / s->h;
      for (int row = 0; row < hPx; row++) {
        int fy = (int)((y - s->y + row * h / hPx) * sy);
        fy = fy < 0 ? 0 : fy >= s->fh ? s->fh - 1 : fy;
        for (int col = 0; col < wPx; col++) {
          int fx = (int)((x - s->x + col * w / wPx) * sx);
          fx = fx < 0 ? 0 : fx >= s->fw ? s->fw - 1 : fx;
          memcpy(out + ((size_t)row * wPx + col) * 4, s->frame + ((size_t)fy * s->fw + fx) * 4, 4);
        }
      }
      pw_thread_loop_unlock(gLoop);
      return 0;
    }
    pw_thread_loop_unlock(gLoop);
    g_usleep(10000);
  }
  snprintf(err, errLen, "no picture of that screen has arrived from PipeWire");
  return 2;
}

// ---- input -----------------------------------------------------------------------
static void notify(const char *method, GVariant *args) {
  GError *e = NULL;
  GVariant *r = g_dbus_connection_call_sync(gBus, PORTAL, PATH, REMOTE, method, args, NULL,
      G_DBUS_CALL_FLAGS_NONE, 3000, NULL, &e);
  if (r) g_variant_unref(r);
  else fprintf(stderr, "portal %s failed: %s\n", method, e ? e->message : "no answer");
  g_clear_error(&e);
}

static GVariant *none(void) {
  GVariantBuilder b;
  g_variant_builder_init(&b, G_VARIANT_TYPE("a{sv}"));
  return g_variant_builder_end(&b);
}

void cu_wl_motion(double x, double y) {
  if (gState != 2) return;
  for (int i = 0; i < gCount; i++) {
    Stream *s = &gStreams[i];
    if (x >= s->x && x < s->x + s->w && y >= s->y && y < s->y + s->h) {
      notify("NotifyPointerMotionAbsolute", g_variant_new("(o@a{sv}udd)", gSession, none(), s->node,
                                                        x - s->x, y - s->y));
      return;
    }
  }
}

// button: 0 left, 1 right, 2 middle
void cu_wl_button(int button, int down) {
  if (gState != 2) return;
  int code = button == 1 ? 0x111 : button == 2 ? 0x112 : 0x110;
  notify("NotifyPointerButton", g_variant_new("(o@a{sv}iu)", gSession, none(), code, (guint32)(down != 0)));
}

// axis: 0 vertical, 1 horizontal; positive steps go down or right
void cu_wl_scroll(int axis, int steps) {
  if (gState != 2 || !steps) return;
  notify("NotifyPointerAxisDiscrete", g_variant_new("(o@a{sv}ui)", gSession, none(), (guint32)axis, steps));
}

void cu_wl_key(uint32_t keysym, int down) {
  if (gState != 2) return;
  notify("NotifyKeyboardKeysym", g_variant_new("(o@a{sv}iu)", gSession, none(), (gint32)keysym,
                                             (guint32)(down != 0)));
}

// The first event of a new virtual keyboard or pointer is lost while apps learn that the
// device exists. Spend it on a Shift tap and a one-pixel wiggle.
static void warm_up(void) {
  cu_wl_key(0xffe1, 1);
  cu_wl_key(0xffe1, 0);
  notify("NotifyPointerMotion", g_variant_new("(o@a{sv}dd)", gSession, none(), 1.0, 0.0));
  notify("NotifyPointerMotion", g_variant_new("(o@a{sv}dd)", gSession, none(), -1.0, 0.0));
  g_usleep(200000);
  for (guint32 down = 2; down-- > 0;)  // BTN_TASK, which nothing uses
    notify("NotifyPointerButton", g_variant_new("(o@a{sv}iu)", gSession, none(), 0x117, down));
  g_usleep(500000);
}

// NULL with err set if the clipboard cannot be used; free() the result.
char *cu_wl_clipboard_get(char *err, int errLen) {
  if (!cu_wl_ready(err, errLen)) return NULL;
  if (!gClipOn) {
    snprintf(err, errLen, "this desktop does not share its clipboard");
    return NULL;
  }
  char *text = clip_read();
  return text ? text : strdup("");
}

int cu_wl_clipboard_set(const char *text, char *err, int errLen) {
  if (!cu_wl_ready(err, errLen)) return 0;
  if (!gClipOn || !clip_offer(text)) {
    snprintf(err, errLen, "this desktop does not share its clipboard");
    return 0;
  }
  return 1;
}

int cu_wl_can_paste(void) { return gState == 2 && gClipOn; }

// Type text the keyboard layout lacks by pasting it, then put the old text back.
void cu_wl_paste(const char *text) {
  if (gState != 2 || !gClipOn) return;
  char *old = clip_read();
  if (clip_offer(text)) {
    g_usleep(50000);
    cu_wl_key(0xffe3, 1);
    g_usleep(10000);
    cu_wl_key('v', 1);
    cu_wl_key('v', 0);
    cu_wl_key(0xffe3, 0);
    g_usleep(300000);
    if (old) clip_offer(old);
  }
  free(old);
}
