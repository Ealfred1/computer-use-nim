// Thin C interface over the macOS frameworks used by computer-use-mcp.
// Strings returned as char* are malloc'd; free them with cu_free.
#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <ImageIO/ImageIO.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <IOKit/pwr_mgt/IOPMLib.h>
#import <CoreAudio/CoreAudio.h>

#define CU_TAG 0x43554E494DLL  // marks events this server injects

extern AXError _AXUIElementGetWindow(AXUIElementRef element, CGWindowID *wid);

void cu_free(void *p) { free(p); }

static char *cu_dup(NSString *s) { return strdup(s ? s.UTF8String : ""); }

static char *cu_json(id obj) {
  NSData *d = [NSJSONSerialization dataWithJSONObject:obj options:0 error:nil];
  if (!d) return strdup("[]");
  char *out = malloc(d.length + 1);
  memcpy(out, d.bytes, d.length);
  out[d.length] = 0;
  return out;
}

static void cu_app_init(void) {
  static dispatch_once_t once;
  dispatch_once(&once, ^{ CGMainDisplayID(); [NSApplication sharedApplication]; });
}

// ---- permissions -----------------------------------------------------------
// kind: 0 screen recording, 1 accessibility, 2 post events, 3 listen events
int cu_permission(int kind, int request) {
  switch (kind) {
    case 0: return request ? CGRequestScreenCaptureAccess() : CGPreflightScreenCaptureAccess();
    case 1: {
      NSDictionary *o = @{(__bridge id)kAXTrustedCheckOptionPrompt: @(request != 0)};
      return AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)o);
    }
    case 2: return request ? CGRequestPostEventAccess() : CGPreflightPostEventAccess();
    case 3: return request ? CGRequestListenEventAccess() : CGPreflightListenEventAccess();
  }
  return 0;
}

// ---- displays --------------------------------------------------------------
typedef struct { uint32_t id; double x, y, w, h, scale; int32_t isMain; } CuDisplay;

int cu_displays(CuDisplay *out, int max) {
  cu_app_init();
  CGDirectDisplayID ids[16];
  uint32_t n = 0;
  if (CGGetActiveDisplayList(16, ids, &n) != kCGErrorSuccess) return 0;
  int count = 0;
  for (uint32_t i = 0; i < n && count < max; i++) {
    CGRect b = CGDisplayBounds(ids[i]);
    CGDisplayModeRef m = CGDisplayCopyDisplayMode(ids[i]);
    double scale = 1.0;
    if (m) {
      size_t pw = CGDisplayModeGetPixelWidth(m), lw = CGDisplayModeGetWidth(m);
      if (lw > 0) scale = (double)pw / (double)lw;
      CGDisplayModeRelease(m);
    }
    out[count++] = (CuDisplay){ids[i], b.origin.x, b.origin.y, b.size.width, b.size.height,
                               scale, CGDisplayIsMain(ids[i]) ? 1 : 0};
  }
  return count;
}

// ---- capture ---------------------------------------------------------------
static SCShareableContent *gContent;
static double gContentAt;

static SCShareableContent *cu_content(int force, char *err, int errLen) {
  double now = CFAbsoluteTimeGetCurrent();
  if (!force && gContent && now - gContentAt < 2.0) return gContent;
  dispatch_semaphore_t sem = dispatch_semaphore_create(0);
  __block SCShareableContent *found = nil;
  __block NSString *why = nil;
  [SCShareableContent getShareableContentExcludingDesktopWindows:NO onScreenWindowsOnly:YES
      completionHandler:^(SCShareableContent *c, NSError *e) {
        found = c;
        why = e.localizedDescription;
        dispatch_semaphore_signal(sem);
      }];
  if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) != 0) {
    snprintf(err, errLen, "timed out waiting for the screen list");
    return nil;
  }
  if (!found) snprintf(err, errLen, "%s", why ? why.UTF8String : "no screen content");
  gContent = found;
  gContentAt = now;
  return found;
}

// Where system alerts (the approval popup is one) are on screen, in global points.
static void cu_alert_rects(NSMutableArray *out) {
  NSArray *list = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID));
  for (NSDictionary *w in list) {
    if (![w[(id)kCGWindowOwnerName] isEqualToString:@"UserNotificationCenter"]) continue;
    CGRect r;
    if (CGRectMakeWithDictionaryRepresentation((CFDictionaryRef)w[(id)kCGWindowBounds], &r))
      [out addObject:[NSValue valueWithRect:NSRectFromCGRect(r)]];
  }
}

static id cu_attr(AXUIElementRef el, CFStringRef name);
static NSString *cu_str(id v);
extern Boolean IsSecureEventInputEnabled(void);

static void cu_find_secure(AXUIElementRef el, int depth, int *visited, NSMutableArray *out) {
  if (depth > 30 || ++*visited > 1500) return;
  if ([cu_str(cu_attr(el, kAXSubroleAttribute)) isEqualToString:@"AXSecureTextField"]) {
    id p = cu_attr(el, kAXPositionAttribute), z = cu_attr(el, kAXSizeAttribute);
    CGPoint at; CGSize size;
    if (p && z && AXValueGetValue((__bridge AXValueRef)p, kAXValueCGPointType, &at) &&
        AXValueGetValue((__bridge AXValueRef)z, kAXValueCGSizeType, &size))
      [out addObject:[NSValue valueWithRect:NSMakeRect(at.x, at.y, size.width, size.height)]];
    return;
  }
  id kids = cu_attr(el, kAXChildrenAttribute);
  if ([kids isKindOfClass:NSArray.class])
    for (id k in kids) cu_find_secure((__bridge AXUIElementRef)k, depth + 1, visited, out);
}

// Password boxes are blacked out. macOS turns secure input on while one has the keyboard, so the
// window is only searched then and an ordinary capture costs nothing extra.
static void cu_secure_rects(NSMutableArray *out) {
  if (!IsSecureEventInputEnabled()) return;
  AXUIElementRef system = AXUIElementCreateSystemWide();
  AXUIElementSetMessagingTimeout(system, 0.3);
  id focused = cu_attr(system, kAXFocusedUIElementAttribute);
  CFRelease(system);
  if (!focused) return;
  id window = cu_attr((__bridge AXUIElementRef)focused, kAXWindowAttribute);
  int visited = 0;
  cu_find_secure((__bridge AXUIElementRef)(window ?: focused), 0, &visited, out);
}

// Black out those places in the captured picture. The exclusion list below can be a moment
// old and miss an alert that has just appeared, which would hand the agent its own approval code.
static void cu_blank(uint8_t *out, int wPx, int hPx, CGRect shot, NSArray *rects) {
  for (NSValue *v in rects) {
    CGRect r = CGRectIntersection(NSRectToCGRect(v.rectValue), shot);
    if (CGRectIsNull(r) || CGRectIsEmpty(r)) continue;
    double sx = wPx / shot.size.width, sy = hPx / shot.size.height;
    int x0 = MAX(0, (int)floor((r.origin.x - shot.origin.x) * sx));
    int y0 = MAX(0, (int)floor((r.origin.y - shot.origin.y) * sy));
    int x1 = MIN(wPx, (int)ceil((CGRectGetMaxX(r) - shot.origin.x) * sx));
    int y1 = MIN(hPx, (int)ceil((CGRectGetMaxY(r) - shot.origin.y) * sy));
    for (int y = y0; y < y1 && x1 > x0; y++) memset(out + ((size_t)y * wPx + x0) * 4, 0, (size_t)(x1 - x0) * 4);
  }
}

// x,y,w,h are display-local points; out receives wPx*hPx BGRA.
int cu_capture(uint32_t displayId, double x, double y, double w, double h,
               int wPx, int hPx, uint8_t *out, char *err, int errLen) {
  cu_app_init();
  @autoreleasepool {
    for (int attempt = 0; attempt < 2; attempt++) {
      SCShareableContent *content = cu_content(attempt, err, errLen);
      if (!content) return 1;
      SCDisplay *display = nil;
      for (SCDisplay *d in content.displays)
        if (d.displayID == displayId) display = d;
      if (!display) continue;
      // Keep the approval popup (drawn by the system notification agent) out of captures.
      NSMutableArray *hidden = [NSMutableArray array];
      for (SCRunningApplication *a in content.applications)
        if ([a.bundleIdentifier isEqualToString:@"com.apple.UserNotificationCenter"] ||
            [a.bundleIdentifier isEqualToString:@"io.github.ealfred1.jarvis"]) [hidden addObject:a];
      SCContentFilter *filter = [[SCContentFilter alloc] initWithDisplay:display
                                                   excludingApplications:hidden exceptingWindows:@[]];
      SCStreamConfiguration *cfg = [SCStreamConfiguration new];
      cfg.sourceRect = CGRectMake(x, y, w, h);
      cfg.width = wPx;
      cfg.height = hPx;
      cfg.showsCursor = NO;
      cfg.pixelFormat = 'BGRA';
      cfg.colorSpaceName = kCGColorSpaceSRGB;
      NSMutableArray *alerts = [NSMutableArray array];
      cu_alert_rects(alerts);  // before and after: one may appear or close during the capture
      dispatch_semaphore_t sem = dispatch_semaphore_create(0);
      __block CGImageRef image = NULL;
      __block NSString *why = nil;
      [SCScreenshotManager captureImageWithFilter:filter configuration:cfg
          completionHandler:^(CGImageRef img, NSError *e) {
            if (img) image = CGImageRetain(img);
            why = e.localizedDescription;
            dispatch_semaphore_signal(sem);
          }];
      if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) != 0) {
        snprintf(err, errLen, "screen capture timed out");
        return 2;
      }
      if (!image) {
        snprintf(err, errLen, "%s", why ? why.UTF8String : "no image");
        continue;
      }
      CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
      CGContextRef ctx = CGBitmapContextCreate(out, wPx, hPx, 8, (size_t)wPx * 4, cs,
          kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
      int rc = 3;
      if (ctx) {
        CGContextDrawImage(ctx, CGRectMake(0, 0, wPx, hPx), image);
        CGContextRelease(ctx);
        rc = 0;
        cu_alert_rects(alerts);
        cu_secure_rects(alerts);
        CGPoint origin = CGDisplayBounds(displayId).origin;
        cu_blank(out, wPx, hPx, CGRectMake(origin.x + x, origin.y + y, w, h), alerts);
      }
      CGColorSpaceRelease(cs);
      CGImageRelease(image);
      return rc;
    }
    return 2;
  }
}

int cu_encode(const uint8_t *bgra, int w, int h, int jpeg, int quality, uint8_t **out, size_t *outLen) {
  @autoreleasepool {
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGDataProviderRef prov = CGDataProviderCreateWithData(NULL, bgra, (size_t)w * h * 4, NULL);
    CGImageRef img = CGImageCreate(w, h, 8, 32, (size_t)w * 4, cs,
        kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little, prov, NULL, false, kCGRenderingIntentDefault);
    NSMutableData *data = [NSMutableData data];
    CGImageDestinationRef dst = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)data,
        jpeg ? CFSTR("public.jpeg") : CFSTR("public.png"), 1, NULL);
    int rc = 1;
    if (img && dst) {
      NSDictionary *props = @{(__bridge id)kCGImageDestinationLossyCompressionQuality: @(quality / 100.0)};
      CGImageDestinationAddImage(dst, img, (__bridge CFDictionaryRef)props);
      if (CGImageDestinationFinalize(dst)) {
        *out = malloc(data.length);
        memcpy(*out, data.bytes, data.length);
        *outLen = data.length;
        rc = 0;
      }
    }
    if (dst) CFRelease(dst);
    if (img) CGImageRelease(img);
    CGDataProviderRelease(prov);
    CGColorSpaceRelease(cs);
    return rc;
  }
}

// ---- input -----------------------------------------------------------------
static CGEventSourceRef cu_source(void) {
  static CGEventSourceRef src;
  static dispatch_once_t once;
  dispatch_once(&once, ^{ src = CGEventSourceCreate(kCGEventSourceStateCombinedSessionState); });
  return src;
}

static void cu_post(CGEventRef e, uint64_t flags) {
  CGEventSetFlags(e, (CGEventFlags)flags);
  CGEventSetIntegerValueField(e, kCGEventSourceUserData, CU_TAG);
  CGEventPost(kCGHIDEventTap, e);
  CFRelease(e);
}

void cu_cursor(double *x, double *y) {
  CGEventRef e = CGEventCreate(NULL);
  CGPoint p = CGEventGetLocation(e);
  CFRelease(e);
  *x = p.x;
  *y = p.y;
}

// action: 0 move, 1 down, 2 up, 3 drag. button: 0 left, 1 right, 2 middle
void cu_mouse(int action, int button, double x, double y, int clickCount, uint64_t flags) {
  static const CGEventType types[3][4] = {
    {kCGEventMouseMoved, kCGEventLeftMouseDown, kCGEventLeftMouseUp, kCGEventLeftMouseDragged},
    {kCGEventMouseMoved, kCGEventRightMouseDown, kCGEventRightMouseUp, kCGEventRightMouseDragged},
    {kCGEventMouseMoved, kCGEventOtherMouseDown, kCGEventOtherMouseUp, kCGEventOtherMouseDragged}};
  CGMouseButton b = button == 1 ? kCGMouseButtonRight : button == 2 ? kCGMouseButtonCenter : kCGMouseButtonLeft;
  CGEventRef e = CGEventCreateMouseEvent(cu_source(), types[button][action], CGPointMake(x, y), b);
  if (!e) return;
  if (clickCount > 0) CGEventSetIntegerValueField(e, kCGMouseEventClickState, clickCount);
  static CGPoint last;
  if (action == 3) {
    CGEventSetIntegerValueField(e, kCGMouseEventDeltaX, llround(x - last.x));
    CGEventSetIntegerValueField(e, kCGMouseEventDeltaY, llround(y - last.y));
  }
  last = CGPointMake(x, y);
  cu_post(e, flags);
}

void cu_scroll(int dy, int dx, uint64_t flags) {
  CGEventRef e = CGEventCreateScrollWheelEvent(cu_source(), kCGScrollEventUnitLine, 2, dy, dx);
  if (e) cu_post(e, flags);
}

void cu_key(uint16_t code, int down, uint64_t flags) {
  CGEventRef e = CGEventCreateKeyboardEvent(cu_source(), code, down != 0);
  if (e) cu_post(e, flags);
}

// One character per event: some apps (Calculator among them) read only the first
// character of a key event and drop the rest.
void cu_unicode(const uint16_t *units, int n) {
  for (int i = 0; i < n;) {
    int len = (units[i] >= 0xD800 && units[i] < 0xDC00 && i + 1 < n) ? 2 : 1;
    for (int down = 1; down >= 0; down--) {
      CGEventRef e = CGEventCreateKeyboardEvent(cu_source(), 0, down);
      if (!e) return;
      CGEventKeyboardSetUnicodeString(e, len, units + i);
      cu_post(e, 0);
    }
    usleep(1500);
    i += len;
  }
}

// ---- clipboard -------------------------------------------------------------
char *cu_clipboard_get(void) {
  @autoreleasepool {
    cu_app_init();
    return cu_dup([NSPasteboard.generalPasteboard stringForType:NSPasteboardTypeString]);
  }
}

int cu_clipboard_set(const char *text) {
  @autoreleasepool {
    cu_app_init();
    NSPasteboard *pb = NSPasteboard.generalPasteboard;
    [pb clearContents];
    return [pb setString:@(text) forType:NSPasteboardTypeString] ? 1 : 0;
  }
}

// ---- windows ---------------------------------------------------------------
static NSDictionary *cu_window_dict(NSDictionary *w) {
  CGRect r = CGRectZero;
  CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)w[(id)kCGWindowBounds], &r);
  pid_t pid = [w[(id)kCGWindowOwnerPID] intValue];
  NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
  return @{
    @"id": w[(id)kCGWindowNumber] ?: @0,
    @"pid": @(pid),
    @"title": w[(id)kCGWindowName] ?: @"",
    @"owner": w[(id)kCGWindowOwnerName] ?: @"",
    @"bundle": app.bundleIdentifier ?: @"",
    @"onscreen": w[(id)kCGWindowIsOnscreen] ?: @NO,
    @"regular": @(app.activationPolicy == NSApplicationActivationPolicyRegular),
    @"x": @(r.origin.x), @"y": @(r.origin.y), @"w": @(r.size.width), @"h": @(r.size.height)};
}

// Normal application windows, front to back. onlyOnScreen=0 includes minimised ones.
char *cu_windows(int onlyOnScreen) {
  @autoreleasepool {
    cu_app_init();
    CGWindowListOption opt = kCGWindowListExcludeDesktopElements |
        (onlyOnScreen ? kCGWindowListOptionOnScreenOnly : kCGWindowListOptionAll);
    NSArray *list = CFBridgingRelease(CGWindowListCopyWindowInfo(opt, kCGNullWindowID));
    NSMutableArray *out = [NSMutableArray array];
    for (NSDictionary *w in list) {
      if ([w[(id)kCGWindowLayer] intValue] != 0) continue;
      NSDictionary *d = cu_window_dict(w);
      if ([d[@"w"] doubleValue] < 40 || [d[@"h"] doubleValue] < 40) continue;
      [out addObject:d];
    }
    return cu_json(out);
  }
}

int cu_front_pid(void) {
  @autoreleasepool {
    cu_app_init();
    AXUIElementRef sys = AXUIElementCreateSystemWide();
    CFTypeRef app = NULL;
    pid_t pid = 0;
    if (AXUIElementCopyAttributeValue(sys, kAXFocusedApplicationAttribute, &app) == kAXErrorSuccess && app) {
      AXUIElementGetPid((AXUIElementRef)app, &pid);
      CFRelease(app);
    }
    CFRelease(sys);
    if (pid == 0) {
      // Without Accessibility: the owner of the frontmost normal window.
      NSArray *list = CFBridgingRelease(CGWindowListCopyWindowInfo(
          kCGWindowListExcludeDesktopElements | kCGWindowListOptionOnScreenOnly, kCGNullWindowID));
      for (NSDictionary *w in list)
        if ([w[(id)kCGWindowLayer] intValue] == 0) return [w[(id)kCGWindowOwnerPID] intValue];
    }
    return pid;
  }
}

// ---- menu bar --------------------------------------------------------------
static id cu_menu_attr(AXUIElementRef el, CFStringRef name) {
  CFTypeRef value = NULL;
  if (AXUIElementCopyAttributeValue(el, name, &value) != kAXErrorSuccess) return nil;
  return CFBridgingRelease(value);
}

// The items under a menu bar item or a submenu item (they sit inside an AXMenu).
static NSArray *cu_menu_items(AXUIElementRef el) {
  NSArray *children = cu_menu_attr(el, kAXChildrenAttribute);
  if (children.count == 1 && [cu_menu_attr((__bridge AXUIElementRef)children[0], kAXRoleAttribute) isEqual:(id)kAXMenuRole])
    return cu_menu_attr((__bridge AXUIElementRef)children[0], kAXChildrenAttribute) ?: @[];
  return @[];
}

static NSString *cu_menu_shortcut(AXUIElementRef el) {
  NSString *key = cu_menu_attr(el, CFSTR("AXMenuItemCmdChar"));
  if (!key.length) return @"";
  int mods = [cu_menu_attr(el, CFSTR("AXMenuItemCmdModifiers")) intValue];
  NSMutableString *s = [NSMutableString string];
  if (!(mods & 8)) [s appendString:@"cmd+"];
  if (mods & 4) [s appendString:@"ctrl+"];
  if (mods & 2) [s appendString:@"option+"];
  if (mods & 1) [s appendString:@"shift+"];
  [s appendString:key.lowercaseString];
  return s;
}

static void cu_menu_walk(NSArray *items, NSString *prefix, int depth, NSMutableArray *out) {
  int count = 0;
  for (id item in items) {
    AXUIElementRef el = (__bridge AXUIElementRef)item;
    NSString *title = cu_menu_attr(el, kAXTitleAttribute);
    if (!title.length || [title isEqual:@"Services"]) continue;
    if (++count > 40 || out.count >= 600) return;  // recent-file lists and the like
    NSString *path = prefix.length ? [NSString stringWithFormat:@"%@ > %@", prefix, title] : title;
    NSArray *below = cu_menu_items(el);
    if (below.count && depth < 3) cu_menu_walk(below, path, depth + 1, out);
    else {
      NSString *keys = cu_menu_shortcut(el);
      [out addObject:keys.length ? [NSString stringWithFormat:@"%@  (%@)", path, keys] : path];
    }
  }
}

static NSString *cu_menu_name(NSString *title) {
  NSString *s = [title stringByReplacingOccurrencesOfString:@"\u2026" withString:@""];
  s = [s stringByReplacingOccurrencesOfString:@"..." withString:@""];
  return [s stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet].lowercaseString;
}

// path is titles joined by newlines. Empty: list every item. Otherwise: choose that item.
char *cu_menu(int pid, const char *path) {
  @autoreleasepool {
    AXUIElementRef app = AXUIElementCreateApplication(pid);
    AXUIElementSetMessagingTimeout(app, 1.5);
    id bar = cu_menu_attr(app, kAXMenuBarAttribute);
    CFRelease(app);
    if (!bar) return cu_json(@{@"error": @"This app has no readable menu bar."});
    NSArray *top = cu_menu_attr((__bridge AXUIElementRef)bar, kAXChildrenAttribute) ?: @[];
    if (top.count > 1) top = [top subarrayWithRange:NSMakeRange(1, top.count - 1)];  // not the Apple menu
    NSString *wanted = @(path);
    if (!wanted.length) {
      NSMutableArray *out = [NSMutableArray array];
      cu_menu_walk(top, @"", 1, out);
      return cu_json(@{@"items": out});
    }
    NSArray *level = top;
    id found = nil;  // held here: moving down a level releases the list it came from
    for (NSString *part in [wanted componentsSeparatedByString:@"\n"]) {
      found = nil;
      NSMutableArray *names = [NSMutableArray array];
      for (id item in level) {
        NSString *title = cu_menu_attr((__bridge AXUIElementRef)item, kAXTitleAttribute);
        if (!title.length) continue;
        [names addObject:title];
        if ([cu_menu_name(title) isEqual:cu_menu_name(part)]) { found = item; break; }
      }
      if (!found) return cu_json(@{@"error": [NSString stringWithFormat:@"No menu item \"%@\".", part], @"available": names});
      level = cu_menu_items((__bridge AXUIElementRef)found);
    }
    if (level.count) {
      NSMutableArray *out = [NSMutableArray array];
      cu_menu_walk(level, wanted, 2, out);
      return cu_json(@{@"error": @"That is a submenu. Choose one of these.", @"available": out});
    }
    if ([cu_menu_attr((__bridge AXUIElementRef)found, kAXEnabledAttribute) isEqual:@NO]) return cu_json(@{@"error": @"That menu item is greyed out right now."});
    AXError result = AXUIElementPerformAction((__bridge AXUIElementRef)found, kAXPressAction);
    if (result != kAXErrorSuccess) return cu_json(@{@"error": [NSString stringWithFormat:@"The app refused the menu item (%d).", result]});
    return cu_json(@{@"chosen": @YES});
  }
}

static AXUIElementRef cu_ax_window(pid_t pid, uint32_t wid) {
  AXUIElementRef app = AXUIElementCreateApplication(pid);
  AXUIElementSetMessagingTimeout(app, 1.5);
  CFTypeRef wins = NULL;
  AXUIElementRef found = NULL;
  if (AXUIElementCopyAttributeValue(app, kAXWindowsAttribute, &wins) == kAXErrorSuccess && wins) {
    for (id w in (__bridge NSArray *)wins) {
      CGWindowID got = 0;
      _AXUIElementGetWindow((__bridge AXUIElementRef)w, &got);
      if (got == wid) { found = (AXUIElementRef)CFRetain((__bridge CFTypeRef)w); break; }
    }
    if (!found && wid == 0 && CFArrayGetCount(wins) > 0)
      found = (AXUIElementRef)CFRetain(CFArrayGetValueAtIndex(wins, 0));
    CFRelease(wins);
  }
  CFRelease(app);
  return found;
}

// An app's main window, or 0. Neither the topmost nor the focused one will do:
// Safari puts autofill panels above the page and gives them the focus.
uint32_t cu_main_window(int pid) {
  @autoreleasepool {
    AXUIElementRef app = AXUIElementCreateApplication(pid);
    AXUIElementSetMessagingTimeout(app, 0.5);
    CFTypeRef win = NULL;
    CGWindowID wid = 0;
    if (AXUIElementCopyAttributeValue(app, kAXMainWindowAttribute, &win) == kAXErrorSuccess && win) {
      _AXUIElementGetWindow((AXUIElementRef)win, &wid);
      CFRelease(win);
    }
    CFRelease(app);
    return wid;
  }
}

// action: 0 focus, 1 minimise, 2 restore, 3 close, 4 set frame. Returns 1 on success.
int cu_window_action(int pid, uint32_t wid, int action, double x, double y, double w, double h) {
  @autoreleasepool {
    cu_app_init();
    AXUIElementRef win = cu_ax_window(pid, wid);
    NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
    int ok = 0;
    if (action == 0) {
      if (win) {
        AXUIElementSetAttributeValue(win, kAXMinimizedAttribute, kCFBooleanFalse);
        AXUIElementSetAttributeValue(win, kAXMainAttribute, kCFBooleanTrue);
        AXUIElementPerformAction(win, kAXRaiseAction);
      }
      AXUIElementRef ax = AXUIElementCreateApplication(pid);
      ok = AXUIElementSetAttributeValue(ax, kAXFrontmostAttribute, kCFBooleanTrue) == kAXErrorSuccess;
      CFRelease(ax);
      if (!ok) ok = [app activateWithOptions:NSApplicationActivateAllWindows] ? 1 : 0;
    } else if (win && (action == 1 || action == 2)) {
      ok = AXUIElementSetAttributeValue(win, kAXMinimizedAttribute,
          action == 1 ? kCFBooleanTrue : kCFBooleanFalse) == kAXErrorSuccess;
    } else if (win && action == 3) {
      CFTypeRef button = NULL;
      if (AXUIElementCopyAttributeValue(win, kAXCloseButtonAttribute, &button) == kAXErrorSuccess && button) {
        ok = AXUIElementPerformAction((AXUIElementRef)button, kAXPressAction) == kAXErrorSuccess;
        CFRelease(button);
      }
    } else if (win && action == 4) {
      CGPoint p = CGPointMake(x, y);
      CGSize s = CGSizeMake(w, h);
      AXValueRef pv = AXValueCreate(kAXValueCGPointType, &p), sv = AXValueCreate(kAXValueCGSizeType, &s);
      AXError a = AXUIElementSetAttributeValue(win, kAXPositionAttribute, pv);
      AXError b = AXUIElementSetAttributeValue(win, kAXSizeAttribute, sv);
      AXUIElementSetAttributeValue(win, kAXPositionAttribute, pv);
      ok = a == kAXErrorSuccess && b == kAXErrorSuccess;
      CFRelease(pv);
      CFRelease(sv);
    }
    if (win) CFRelease(win);
    return ok;
  }
}

// Visible area of the screen containing (x, y): excludes the menu bar and Dock.
void cu_visible_frame(double x, double y, double *ox, double *oy, double *ow, double *oh) {
  @autoreleasepool {
    cu_app_init();
    double primaryH = CGDisplayBounds(CGMainDisplayID()).size.height;
    for (NSScreen *s in NSScreen.screens) {
      NSRect f = s.frame, v = s.visibleFrame;
      double top = primaryH - NSMaxY(f);
      if (x >= f.origin.x && x < NSMaxX(f) && y >= top && y < top + f.size.height) {
        *ox = v.origin.x; *oy = primaryH - NSMaxY(v); *ow = v.size.width; *oh = v.size.height;
        return;
      }
    }
    CGRect b = CGDisplayBounds(CGMainDisplayID());
    *ox = b.origin.x; *oy = b.origin.y; *ow = b.size.width; *oh = b.size.height;
  }
}

// Open an app name, bundle id, file or URL without going through a shell.
int cu_launch(const char *target, const char *args, const char *cwd) {
  @autoreleasepool {
    cu_app_init();
    NSString *t = @(target);
    NSMutableArray *argv = [NSMutableArray array];
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *path = t.stringByExpandingTildeInPath;
    if (strlen(cwd) > 0 && !path.absolutePath) path = [@(cwd) stringByAppendingPathComponent:path];
    NSURL *url = [NSURL URLWithString:t];
    if ([fm fileExistsAtPath:path]) [argv addObject:path];
    else if (url.scheme.length > 1) [argv addObject:t];
    else if ([NSWorkspace.sharedWorkspace URLForApplicationWithBundleIdentifier:t]) [argv addObjectsFromArray:@[@"-b", t]];
    else [argv addObjectsFromArray:@[@"-a", t]];
    // For an app named by name or bundle id, files and addresses are things to open
    // (that also works when it is already running). Everything else, and everything
    // for an explicit path, is passed as command-line arguments.
    BOOL byName = [argv.firstObject isEqual:@"-a"] || [argv.firstObject isEqual:@"-b"];
    NSMutableArray *rest = [NSMutableArray array];
    for (NSString *a in [@(args) componentsSeparatedByString:@"\x1f"]) {
      if (!a.length) continue;
      NSString *full = a.stringByExpandingTildeInPath;
      if (byName && ![a hasPrefix:@"-"] && ([a containsString:@"://"] || (full.absolutePath && [fm fileExistsAtPath:full])))
        [argv addObject:[a containsString:@"://"] ? a : full];
      else
        [rest addObject:a];
    }
    if (rest.count) {
      [argv addObject:@"--args"];
      [argv addObjectsFromArray:rest];
    }
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/open"];
    task.arguments = argv;
    task.standardOutput = NSFileHandle.fileHandleWithNullDevice;
    task.standardError = NSFileHandle.fileHandleWithNullDevice;
    if (![task launchAndReturnError:nil]) return 0;
    [task waitUntilExit];
    return task.terminationStatus == 0;
  }
}

// Runs a JavaScript-for-Automation script, never through a shell. args are split on \x1f.
char *cu_osascript(const char *script, const char *args, int seconds) {
  @autoreleasepool {
    NSMutableArray *argv = [@[@"-l", @"JavaScript", @"-e", @(script)] mutableCopy];
    [argv addObjectsFromArray:[@(args) componentsSeparatedByString:@"\x1f"]];
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/osascript"];
    task.arguments = argv;
    NSPipe *outPipe = NSPipe.pipe, *errPipe = NSPipe.pipe;
    task.standardOutput = outPipe;
    task.standardError = errPipe;
    if (![task launchAndReturnError:nil])
      return cu_json(@{@"status": @1, @"timedOut": @NO, @"out": @"", @"err": @"could not start osascript"});
    __block BOOL timedOut = NO;
    dispatch_block_t stop = dispatch_block_create(0, ^{ timedOut = YES; [task terminate]; });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, seconds * NSEC_PER_SEC), dispatch_get_global_queue(0, 0), stop);
    __block NSData *err = nil;  // both pipes are drained at once, or a full one would stall the script
    dispatch_group_t group = dispatch_group_create();
    dispatch_group_async(group, dispatch_get_global_queue(0, 0), ^{
      err = [errPipe.fileHandleForReading readDataToEndOfFile];
    });
    NSData *out = [outPipe.fileHandleForReading readDataToEndOfFile];
    dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
    [task waitUntilExit];
    dispatch_block_cancel(stop);
    return cu_json(@{@"status": @(task.terminationStatus), @"timedOut": @(timedOut),
      @"out": [[NSString alloc] initWithData:out encoding:NSUTF8StringEncoding] ?: @"",
      @"err": [[NSString alloc] initWithData:err encoding:NSUTF8StringEncoding] ?: @""});
  }
}

// ---- power and notices -----------------------------------------------------
void cu_notice(const char *title, const char *body, double seconds) {
  CFStringRef t = CFStringCreateWithCString(NULL, title, kCFStringEncodingUTF8);
  CFStringRef b = CFStringCreateWithCString(NULL, body, kCFStringEncodingUTF8);
  if (t && b)
    CFUserNotificationDisplayNotice(seconds, kCFUserNotificationNoteAlertLevel, NULL, NULL, NULL, t, b, CFSTR("OK"));
  if (t) CFRelease(t);
  if (b) CFRelease(b);
}

// ---- watching the person (emergency stop) ----------------------------------
// kind: 1 key down, 2 key up, 3 mouse delta
typedef void (*CuTapFn)(void *ctx, int kind, int code, int dx, int dy, double x, double y);
typedef struct { CuTapFn fn; void *ctx; CFMachPortRef port; CFRunLoopRef loop; int *stopping; } CuTap;

static CGEventRef cu_tap_cb(CGEventTapProxy proxy, CGEventType type, CGEventRef e, void *refcon) {
  CuTap *t = refcon;
  if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
    CGEventTapEnable(t->port, true);
    return e;
  }
  // Only a person counts: injected events carry our tag or the posting process id.
  if (CGEventGetIntegerValueField(e, kCGEventSourceUserData) == CU_TAG ||
      CGEventGetIntegerValueField(e, kCGEventSourceUnixProcessID) != 0)
    return e;
  CGPoint p = CGEventGetLocation(e);
  int code = (int)CGEventGetIntegerValueField(e, kCGKeyboardEventKeycode);
  if (type == kCGEventKeyDown) t->fn(t->ctx, 1, code, 0, 0, p.x, p.y);
  else if (type == kCGEventKeyUp) t->fn(t->ctx, 2, code, 0, 0, p.x, p.y);
  else if (type == kCGEventFlagsChanged) {
    CGEventFlags f = CGEventGetFlags(e);
    uint64_t bit = 0;
    switch (code) {
      case 56: bit = 0x2; break;      case 60: bit = 0x4; break;      // shift
      case 59: bit = 0x1; break;      case 62: bit = 0x2000; break;   // control
      case 58: bit = 0x20; break;     case 61: bit = 0x40; break;     // option
      case 55: bit = 0x8; break;      case 54: bit = 0x10; break;     // command
      case 57: bit = kCGEventFlagMaskAlphaShift; break;
    }
    if (bit) t->fn(t->ctx, (f & bit) ? 1 : 2, code, 0, 0, p.x, p.y);
  } else {
    t->fn(t->ctx, 3, 0, (int)CGEventGetIntegerValueField(e, kCGMouseEventDeltaX),
          (int)CGEventGetIntegerValueField(e, kCGMouseEventDeltaY), p.x, p.y);
  }
  return e;
}

// Blocks until *stopping becomes non-zero. Calls ready(ctx, ok) once.
void cu_run_tap(CuTapFn fn, void (*ready)(void *, int), void *ctx, int *stopping) {
  @autoreleasepool {
    cu_app_init();
    static CuTap tap;
    CuTap *t = malloc(sizeof(CuTap));
    *t = (CuTap){fn, ctx, NULL, CFRunLoopGetCurrent(), stopping};
    CGEventMask mask = CGEventMaskBit(kCGEventKeyDown) | CGEventMaskBit(kCGEventKeyUp) |
        CGEventMaskBit(kCGEventFlagsChanged) | CGEventMaskBit(kCGEventMouseMoved) |
        CGEventMaskBit(kCGEventLeftMouseDragged) | CGEventMaskBit(kCGEventRightMouseDragged);
    if (CGPreflightListenEventAccess() || AXIsProcessTrusted())
      t->port = CGEventTapCreate(kCGSessionEventTap, kCGHeadInsertEventTap, kCGEventTapOptionListenOnly,
                                 mask, cu_tap_cb, t);
    if (!t->port) {
      ready(ctx, 0);
      free(t);
      return;
    }
    CFRunLoopSourceRef src = CFMachPortCreateRunLoopSource(NULL, t->port, 0);
    CFRunLoopAddSource(CFRunLoopGetCurrent(), src, kCFRunLoopCommonModes);
    CGEventTapEnable(t->port, true);
    ready(ctx, 1);
    while (!__atomic_load_n(stopping, __ATOMIC_SEQ_CST))
      CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.1, false);
    CGEventTapEnable(t->port, false);
    CFRunLoopRemoveSource(CFRunLoopGetCurrent(), src, kCFRunLoopCommonModes);
    CFRelease(src);
    CFRelease(t->port);
    free(t);
  }
}

// ---- accessibility tree ----------------------------------------------------
static NSMutableDictionary<NSNumber *, NSArray *> *gSnaps;
static int64_t gNextSnap = 1;

static id cu_attr(AXUIElementRef el, CFStringRef name) {
  CFTypeRef v = NULL;
  if (AXUIElementCopyAttributeValue(el, name, &v) != kAXErrorSuccess || !v) return nil;
  return CFBridgingRelease(v);
}

static NSString *cu_str(id v) {
  if ([v isKindOfClass:NSString.class]) return v;
  if ([v isKindOfClass:NSNumber.class]) return [v stringValue];
  if ([v isKindOfClass:NSURL.class]) return [v absoluteString];
  return @"";
}

// Fetches the children in the same round trip as the attributes when asked, so a walk asks each element once.
static NSDictionary *cu_node(AXUIElementRef el, int depth, NSArray **kids) {
  NSArray *names = @[(id)kAXRoleAttribute, (id)kAXSubroleAttribute, (id)kAXTitleAttribute,
      (id)kAXDescriptionAttribute, (id)kAXValueAttribute, (id)kAXEnabledAttribute,
      (id)kAXFocusedAttribute, (id)kAXPositionAttribute, (id)kAXSizeAttribute,
      (id)kAXIdentifierAttribute, (id)kAXHelpAttribute, (id)kAXSelectedAttribute,
      (id)kAXExpandedAttribute, (id)kAXChildrenAttribute];
  CFArrayRef raw = NULL;
  AXUIElementCopyMultipleAttributeValues(el, (__bridge CFArrayRef)names, 0, &raw);
  if (!raw) return nil;
  NSArray *v = CFBridgingRelease(raw);
  id (^get)(NSUInteger) = ^id(NSUInteger i) {
    id o = v[i];
    if (o == (id)kCFNull) return nil;
    if (CFGetTypeID((__bridge CFTypeRef)o) == AXValueGetTypeID() &&
        AXValueGetType((__bridge AXValueRef)o) == kAXValueAXErrorType) return nil;
    return o;
  };
  if (kids && [get(13) isKindOfClass:NSArray.class]) *kids = get(13);
  CGPoint p = CGPointZero;
  CGSize s = CGSizeZero;
  if (get(7)) AXValueGetValue((__bridge AXValueRef)get(7), kAXValueCGPointType, &p);
  if (get(8)) AXValueGetValue((__bridge AXValueRef)get(8), kAXValueCGSizeType, &s);
  NSString *subrole = cu_str(get(1));
  BOOL password = [subrole isEqualToString:(id)kAXSecureTextFieldSubrole];
  NSString *title = cu_str(get(2));
  if (!title.length) title = cu_str(get(3));
  return @{
    @"depth": @(depth), @"role": cu_str(get(0)), @"subrole": subrole, @"name": title,
    @"value": password ? @"" : cu_str(get(4)), @"password": @(password),
    @"enabled": @((BOOL)(get(5) ? [get(5) boolValue] : YES)), @"focused": @([get(6) boolValue]),
    @"id": cu_str(get(9)), @"help": cu_str(get(10)),
    @"selected": get(11) ? @([get(11) boolValue]) : (id)kCFNull,
    @"expanded": get(12) ? @([get(12) boolValue]) : (id)kCFNull,
    @"x": @(p.x), @"y": @(p.y), @"w": @(s.width), @"h": @(s.height)};
}

static void cu_walk(AXUIElementRef el, int depth, int maxDepth, int maxVisit, int *visited,
                    NSMutableArray *nodes, NSMutableArray *refs) {
  if (*visited >= maxVisit || depth > maxDepth) return;
  (*visited)++;
  NSArray *kids = nil;
  NSDictionary *n = cu_node(el, depth, &kids);
  if (n) {
    [nodes addObject:n];
    [refs addObject:(__bridge id)el];
  }
  for (id k in kids) cu_walk((__bridge AXUIElementRef)k, depth + 1, maxDepth, maxVisit, visited, nodes, refs);
}

// A row or button often carries no name of its own, only text inside it (every entry in
// System Settings' sidebar). Without this they all reach the model as blank rows.
static void cu_name_from_text(NSMutableArray *nodes) {
  NSSet *blank = [NSSet setWithArray:@[ @"AXRow", @"AXCell", @"AXButton", @"AXLink", @"AXMenuButton" ]];
  for (NSUInteger i = 0; i < nodes.count; i++) {
    NSDictionary *n = nodes[i];
    if (![blank containsObject:n[@"role"]] || [n[@"name"] length] || [n[@"value"] length]) continue;
    NSMutableArray *words = [NSMutableArray array];
    for (NSUInteger j = i + 1; j < nodes.count && words.count < 4; j++) {
      NSDictionary *inner = nodes[j];
      if ([inner[@"depth"] intValue] <= [n[@"depth"] intValue]) break;
      if (![inner[@"role"] isEqual:@"AXStaticText"]) continue;
      NSString *text = [inner[@"value"] length] ? inner[@"value"] : inner[@"name"];
      if (text.length && ![words containsObject:text]) [words addObject:text];
    }
    if (!words.count) continue;
    NSMutableDictionary *named = [n mutableCopy];
    named[@"name"] = [words componentsJoinedByString:@" "];
    nodes[i] = named;
  }
}

static BOOL cu_is_chromium_browser(pid_t pid) {
  NSString *b = [NSRunningApplication runningApplicationWithProcessIdentifier:pid].bundleIdentifier ?: @"";
  for (NSString *prefix in @[ @"com.google.Chrome", @"org.chromium.", @"com.brave.Browser", @"com.microsoft.edgemac",
                              @"company.thebrowser.", @"com.vivaldi.", @"com.operasoftware." ])
    if ([b hasPrefix:prefix]) return YES;
  return NO;
}

// Electron apps (VS Code, Cursor, Claude and so on) draw their whole window as a web page.
static BOOL cu_is_electron(pid_t pid) {
  NSURL *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid].bundleURL;
  NSString *fw = [app.path stringByAppendingPathComponent:@"Contents/Frameworks/Electron Framework.framework"];
  return fw && [NSFileManager.defaultManager fileExistsAtPath:fw];
}

// Whether the web content has been built: a web area with something inside it.
static BOOL cu_has_web_page(NSArray *nodes) {
  for (NSUInteger i = 0; i < nodes.count; i++)
    if ([nodes[i][@"role"] isEqual:@"AXWebArea"]) return nodes.count > i + 5;
  return NO;
}

// The icons at the right of the menu bar, with where each one is. They belong to many apps, so no
// window snapshot shows them. Returns JSON {"items":[{"app","name","x","y","w","h"}]}.
char *cu_menubar_extras(void) {
  @autoreleasepool {
    cu_app_init();
    NSMutableArray *items = [NSMutableArray array];
    for (NSRunningApplication *run in NSWorkspace.sharedWorkspace.runningApplications) {
      AXUIElementRef app = AXUIElementCreateApplication(run.processIdentifier);
      AXUIElementSetMessagingTimeout(app, 0.1);
      id bar = cu_attr(app, CFSTR("AXExtrasMenuBar"));
      CFRelease(app);
      if (!bar) continue;
      id kids = cu_attr((__bridge AXUIElementRef)bar, kAXChildrenAttribute);
      if (![kids isKindOfClass:NSArray.class]) continue;
      for (id kid in kids) {
        NSDictionary *n = cu_node((__bridge AXUIElementRef)kid, 0, NULL);
        // Hidden ones are parked off the bar.
        if (!n || [n[@"w"] doubleValue] <= 0 || [n[@"y"] doubleValue] > 60) continue;
        NSString *name = [n[@"name"] length] ? n[@"name"] : (run.localizedName ?: @"");
        [items addObject:@{@"app": run.localizedName ?: @"", @"name": name,
                           @"x": n[@"x"], @"y": n[@"y"], @"w": n[@"w"], @"h": n[@"h"]}];
      }
    }
    return cu_json(@{@"items": items});
  }
}

// Sliders of the front app and of Control Center, whose panel no window snapshot shows.
static NSMutableArray *gSliders;

static double cu_fraction(AXUIElementRef el) {
  id v = cu_attr(el, kAXValueAttribute), lo = cu_attr(el, kAXMinValueAttribute), hi = cu_attr(el, kAXMaxValueAttribute);
  if (![v isKindOfClass:NSNumber.class]) return -1;
  double min = lo ? [lo doubleValue] : 0, max = hi ? [hi doubleValue] : 1;
  return max > min ? ([v doubleValue] - min) / (max - min) : -1;
}

static void cu_find_sliders(AXUIElementRef el, NSString *above, int depth, int *visited, NSMutableArray *out) {
  if (depth > 25 || ++*visited > 2000) return;
  NSArray *kids = nil;
  NSDictionary *n = cu_node(el, depth, &kids);
  if (!n) return;
  NSString *name = n[@"name"];
  if ([n[@"role"] isEqual:@"AXSlider"]) {
    double f = cu_fraction(el);
    if (f >= 0 && [n[@"w"] doubleValue] > 0) {
      // An unnamed slider is known by the box around it.
      NSString *label = name.length ? (above.length ? [NSString stringWithFormat:@"%@ %@", above, name] : name) : above;
      [out addObject:@{@"index": @(gSliders.count), @"name": label ?: @"", @"value": @(f),
                       @"x": n[@"x"], @"y": n[@"y"], @"w": n[@"w"], @"h": n[@"h"]}];
      [gSliders addObject:(__bridge id)el];
    }
  }
  NSString *next = name.length ? name : above;
  for (id k in kids) {
    // A heading beside a slider names it.
    id role = cu_attr((__bridge AXUIElementRef)k, kAXRoleAttribute);
    if ([role isEqual:@"AXStaticText"]) {
      NSString *text = cu_str(cu_attr((__bridge AXUIElementRef)k, kAXValueAttribute));
      if (text.length) next = text;
    }
    cu_find_sliders((__bridge AXUIElementRef)k, next, depth + 1, visited, out);
  }
}

char *cu_sliders(int pid) {
  @autoreleasepool {
    cu_app_init();
    gSliders = [NSMutableArray array];
    NSMutableArray *out = [NSMutableArray array];
    NSMutableArray *pids = [NSMutableArray arrayWithObject:@(pid)];
    for (NSRunningApplication *run in [NSRunningApplication runningApplicationsWithBundleIdentifier:@"com.apple.controlcenter"])
      [pids addObject:@(run.processIdentifier)];
    for (NSNumber *p in pids) {
      AXUIElementRef app = AXUIElementCreateApplication(p.intValue);
      AXUIElementSetMessagingTimeout(app, 1.0);
      id windows = cu_attr(app, kAXWindowsAttribute);
      CFRelease(app);
      if (![windows isKindOfClass:NSArray.class]) continue;
      int visited = 0;
      for (id w in windows) cu_find_sliders((__bridge AXUIElementRef)w, @"", 0, &visited, out);
    }
    return cu_json(@{@"sliders": out});
  }
}

// Sets a slider found by cu_sliders and returns where it ended up, 0..1, or -1.
double cu_slider_set(int index, double fraction) {
  @autoreleasepool {
    if (index < 0 || index >= (int)gSliders.count) return -1;
    AXUIElementRef el = (__bridge AXUIElementRef)gSliders[index];
    id lo = cu_attr(el, kAXMinValueAttribute), hi = cu_attr(el, kAXMaxValueAttribute);
    double min = lo ? [lo doubleValue] : 0, max = hi ? [hi doubleValue] : 1;
    AXUIElementSetAttributeValue(el, kAXValueAttribute, (__bridge CFTypeRef)@(min + fraction * (max - min)));
    usleep(120000);
    return cu_fraction(el);
  }
}

// Whether an app is making sound, leaving out our own processes and the caller's. 1 yes, 0 no, -1 unknown.
int cu_sound_playing(int ignorePid) {
  if (@available(macOS 14.4, *)) {
    AudioObjectPropertyAddress list = {kAudioHardwarePropertyProcessObjectList, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &list, 0, NULL, &size) != noErr) return -1;
    AudioObjectID ids[size / sizeof(AudioObjectID) + 1];
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &list, 0, NULL, &size, ids) != noErr) return -1;
    for (UInt32 i = 0; i < size / sizeof(AudioObjectID); i++) {
      pid_t pid = 0;
      UInt32 running = 0, one = sizeof(pid), two = sizeof(running);
      AudioObjectPropertyAddress who = {kAudioProcessPropertyPID, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
      AudioObjectPropertyAddress out = {kAudioProcessPropertyIsRunningOutput, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
      AudioObjectGetPropertyData(ids[i], &who, 0, NULL, &one, &pid);
      AudioObjectGetPropertyData(ids[i], &out, 0, NULL, &two, &running);
      if (running && pid != ignorePid && pid != getpid()) return 1;
    }
    return 0;
  }
  return -1;
}

// Presses a media key (16 play/pause, 17 next, 18 previous). The system hands it to whatever is playing
// media, without bringing that app forward or touching the mouse.
void cu_media_key(int key) {
  @autoreleasepool {
    cu_app_init();
    for (int down = 1; down >= 0; down--) {
      NSInteger state = down ? 0xA : 0xB;
      NSEvent *e = [NSEvent otherEventWithType:NSEventTypeSystemDefined location:NSZeroPoint
                                 modifierFlags:(NSEventModifierFlags)(state << 8) timestamp:0 windowNumber:0
                                       context:nil subtype:8 data1:(key << 16) | (state << 8) data2:-1];
      CGEventPost(kCGHIDEventTap, e.CGEvent);
    }
  }
}

// Returns JSON {"text":...} with what is highlighted in the focused control.
char *cu_selected_text(void) {
  @autoreleasepool {
    cu_app_init();
    AXUIElementRef system = AXUIElementCreateSystemWide();
    AXUIElementSetMessagingTimeout(system, 1.0);
    id focused = cu_attr(system, kAXFocusedUIElementAttribute);
    CFRelease(system);
    NSString *text = @"";
    if (focused && ![cu_str(cu_attr((__bridge AXUIElementRef)focused, kAXSubroleAttribute)) isEqualToString:@"AXSecureTextField"])
      text = cu_str(cu_attr((__bridge AXUIElementRef)focused, kAXSelectedTextAttribute)) ?: @"";
    return cu_json(@{@"text": text});
  }
}

// Returns JSON {"snap":n,"title":..,"truncated":bool,"nodes":[...]} or NULL.
char *cu_ax_snapshot(int pid, uint32_t wid, int maxDepth, int maxVisit) {
  @autoreleasepool {
    cu_app_init();
    AXUIElementRef app = AXUIElementCreateApplication(pid);
    AXUIElementSetMessagingTimeout(app, 1.5);
    // Electron and Chromium apps only build their tree when asked.
    AXUIElementSetAttributeValue(app, CFSTR("AXManualAccessibility"), kCFBooleanTrue);
    // Chromium browsers ignore that and use this one (they report an error yet act on it).
    // Only for them: in other apps it changes how windows move.
    BOOL chromium = cu_is_chromium_browser(pid);
    if (chromium) AXUIElementSetAttributeValue(app, CFSTR("AXEnhancedUserInterface"), kCFBooleanTrue);
    CFRelease(app);
    BOOL web = chromium || cu_is_electron(pid);
    AXUIElementRef win = cu_ax_window(pid, wid);
    // A browser that has just been asked to build its tree can be too busy to answer.
    for (int again = 0; !win && web && again < 5; again++) {
      usleep(400000);
      win = cu_ax_window(pid, wid);
    }
    if (!win) return NULL;
    NSMutableArray *nodes = [NSMutableArray array], *refs = [NSMutableArray array];
    int visited = 0;
    cu_walk(win, 0, maxDepth, maxVisit, &visited, nodes, refs);
    // The first request after switching it on can arrive before the page's tree exists.
    for (int again = 0; web && again < 8 && !cu_has_web_page(nodes); again++) {
      usleep(400000);
      [nodes removeAllObjects];
      [refs removeAllObjects];
      visited = 0;
      cu_walk(win, 0, maxDepth, maxVisit, &visited, nodes, refs);
    }
    cu_name_from_text(nodes);
    NSString *title = cu_str(cu_attr(win, kAXTitleAttribute));
    CFRelease(win);
    if (!gSnaps) gSnaps = [NSMutableDictionary dictionary];
    int64_t snap = gNextSnap++;
    gSnaps[@(snap)] = refs;
    return cu_json(@{@"snap": @(snap), @"title": title, @"truncated": @(visited >= maxVisit), @"nodes": nodes});
  }
}

void cu_ax_release(int64_t snap) { [gSnaps removeObjectForKey:@(snap)]; }

static AXUIElementRef cu_ref(int64_t snap, int index) {
  NSArray *refs = gSnaps[@(snap)];
  if (!refs || index < 0 || index >= (int)refs.count) return NULL;
  return (__bridge AXUIElementRef)refs[index];
}

// Current state of one element as JSON; "gone":true when it no longer exists.
char *cu_ax_info(int64_t snap, int index) {
  @autoreleasepool {
    AXUIElementRef el = cu_ref(snap, index);
    NSDictionary *n = el ? cu_node(el, 0, NULL) : nil;
    if (!n || ![n[@"role"] length]) return cu_json(@{@"gone": @YES});
    return cu_json(n);
  }
}

int cu_ax_perform(int64_t snap, int index, const char *action) {
  @autoreleasepool {
    AXUIElementRef el = cu_ref(snap, index);
    if (!el) return 0;
    return AXUIElementPerformAction(el, (__bridge CFStringRef)@(action)) == kAXErrorSuccess;
  }
}

int cu_ax_set_string(int64_t snap, int index, const char *attr, const char *value) {
  @autoreleasepool {
    AXUIElementRef el = cu_ref(snap, index);
    if (!el) return 0;
    return AXUIElementSetAttributeValue(el, (__bridge CFStringRef)@(attr), (__bridge CFTypeRef)@(value)) == kAXErrorSuccess;
  }
}

int cu_ax_set_bool(int64_t snap, int index, const char *attr, int value) {
  @autoreleasepool {
    AXUIElementRef el = cu_ref(snap, index);
    if (!el) return 0;
    return AXUIElementSetAttributeValue(el, (__bridge CFStringRef)@(attr),
        value ? kCFBooleanTrue : kCFBooleanFalse) == kAXErrorSuccess;
  }
}

// Set a scroll area's scroll bar (0..1). axis 0 vertical, 1 horizontal. Returns new value or -1.
double cu_ax_scroll(int64_t snap, int index, int axis, double value) {
  @autoreleasepool {
    AXUIElementRef el = cu_ref(snap, index);
    if (!el) return -1;
    id bar = cu_attr(el, axis == 0 ? kAXVerticalScrollBarAttribute : kAXHorizontalScrollBarAttribute);
    if (!bar) return -1;
    if (value >= 0)
      AXUIElementSetAttributeValue((__bridge AXUIElementRef)bar, kAXValueAttribute, (__bridge CFTypeRef)@(value));
    id now = cu_attr((__bridge AXUIElementRef)bar, kAXValueAttribute);
    return now ? [now doubleValue] : -1;
  }
}
