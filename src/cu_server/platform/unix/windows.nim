## macOS window discovery and control. The "hwnd" handed to clients is the
## system window number: stable for the life of the window and never reused
## while you stay logged in.

import std/[json, monotimes, options, os, strutils, times]
import nim_wincap/types as wctypes
import ../../coords
import ./[capture, shim]

export capture.listMonitors, capture.primaryMonitor, capture.enableDpiAwareness

type
  HWND* = int

  WindowSummary* = object
    hwnd*: int64
    pid*: int32
    title*: string
    className*: string      ## bundle id of the owning app
    appName*: string
    rect*: wctypes.Rect
    minimized*: bool
    maximized*: bool

  FocusResult* = object
    focused*: bool
    strategy*: string

  WindowCancelCheck* = proc(): bool {.gcsafe.}

proc rawWindows(onlyOnScreen: bool, namedOnly = false): seq[WindowSummary] {.gcsafe.} =
  if not onWayland(): requireDesktop("list windows")
  let ds = displays()
  let data = takeString(cu_windows(cint(ord(onlyOnScreen))))
  if data.len == 0:
    if onWayland():
      raise newException(CatchableError, "I can't see your windows: GNOME needs my extension for that. Copy " &
        "src/cu_server/platform/linux/gnome-extension to ~/.local/share/gnome-shell/extensions/computer-use@computer-use-nim, " &
        "log out and in, then run: gnome-extensions enable computer-use@computer-use-nim")
    return
  for n in parseJson(data):
    let x = n["x"].getFloat()
    let y = n["y"].getFloat()
    let w = n["w"].getFloat()
    let h = n["h"].getFloat()
    let tl = toPixel(ds, x, y)
    let br = toPixel(ds, x + w - 1, y + h - 1)
    let owner = n["owner"].getStr()
    let title = n["title"].getStr()
    # Off screen, apps keep unnamed helper windows and agents keep hidden ones.
    if namedOnly and not n["onscreen"].getBool() and
       (title.len == 0 or not n.getOrDefault("regular").getBool(true)): continue
    result.add(WindowSummary(
      hwnd: n["id"].getBiggestInt(), pid: int32(n["pid"].getInt()),
      title: (if title.len > 0: title else: owner),
      className: n["bundle"].getStr(), appName: owner,
      rect: wctypes.Rect(left: tl.x, top: tl.y, right: br.x + 1, bottom: br.y + 1),
      minimized: not n["onscreen"].getBool()))

proc listVisibleWindows*(filterText: string = ""): seq[WindowSummary] {.gcsafe.} =
  let needle = filterText.strip().toLowerAscii()
  for w in rawWindows(onlyOnScreen = true):
    if needle.len == 0 or needle in w.title.toLowerAscii() or needle in w.className.toLowerAscii() or
       needle in w.appName.toLowerAscii():
      result.add(w)

proc matches(w: WindowSummary, needle: string): bool =
  needle.len == 0 or needle in w.title.toLowerAscii() or needle in w.className.toLowerAscii() or
    needle in w.appName.toLowerAscii()

proc listAllWindows*(filterText: string = ""): seq[WindowSummary] {.gcsafe.} =
  ## The windows on screen, then the ones that are minimised, hidden or on another desktop.
  let needle = filterText.strip().toLowerAscii()
  result = listVisibleWindows(filterText)
  var seen: seq[int64]
  for w in result: seen.add(w.hwnd)
  for w in rawWindows(onlyOnScreen = false, namedOnly = true):
    if w.minimized and w.hwnd notin seen and w.matches(needle): result.add(w)

proc findById(id: int64): Option[WindowSummary] {.gcsafe.} =
  for w in rawWindows(onlyOnScreen = false):
    if w.hwnd == id: return some(w)
  none(WindowSummary)

proc findWindowByFilter*(titleContains: string = "", hwndVal: int64 = 0,
                         offScreen = true): Option[WindowSummary] {.gcsafe.} =
  if hwndVal != 0:
    return findById(hwndVal)
  if titleContains.strip().len == 0:
    return none(WindowSummary)
  let m = if offScreen: listAllWindows(titleContains) else: listVisibleWindows(titleContains)
  if m.len > 0: some(m[0]) else: none(WindowSummary)

proc getActiveWindowSummary*(): Option[WindowSummary] {.gcsafe.} =
  let pid = int32(cu_front_pid())
  let all = rawWindows(onlyOnScreen = true)
  when defined(macosx):
    let main = int64(cu_main_window(cint(pid)))
    for w in all:
      if w.pid == pid and int64(w.hwnd) == main: return some(w)
  for w in all:
    if w.pid == pid: return some(w)
  none(WindowSummary)

proc activeWindowId*(): int64 {.gcsafe.} =
  let a = getActiveWindowSummary()
  if a.isSome: a.get().hwnd else: 0

proc getWindowRectPhysical*(hwnd: HWND): wctypes.Rect {.gcsafe.} =
  let w = findById(int64(hwnd))
  if w.isSome: w.get().rect else: wctypes.Rect()

proc checkPrivacyBlock*(privateApps: openArray[string]): string {.gcsafe.} =
  if privateApps.len == 0: return ""
  let a = getActiveWindowSummary()
  if a.isNone: return ""
  let w = a.get()
  for pat in privateApps:
    let p = pat.toLowerAscii()
    if p.len > 0 and (p in w.title.toLowerAscii() or p in w.appName.toLowerAscii() or p in w.className.toLowerAscii()):
      return w.appName

proc isUncPathServer*(path: string): bool =
  let p = path.strip().toLowerAscii()
  p.startsWith("\\\\") or p.startsWith("//") or p.startsWith("smb:") or p.startsWith("afp:") or p.startsWith("nfs:")

proc requireAccessibility() =
  if not hasAccessibility():
    discard cu_permission(1, 1)
    raise permissionError("move or focus windows", "Accessibility")

proc action(w: WindowSummary, code: int, x = 0.0, y = 0.0, width = 0.0, height = 0.0): bool =
  cu_window_action(cint(w.pid), uint32(w.hwnd), cint(code), x, y, width, height) != 0

proc ensureForegroundDetailed*(target: HWND, allowSamePidModal: bool = true): FocusResult {.gcsafe.} =
  let w = findById(int64(target))
  if w.isNone: return FocusResult(focused: false, strategy: "invalid_hwnd")
  let front = getActiveWindowSummary()
  if front.isSome and front.get().hwnd == int64(target):
    return FocusResult(focused: true, strategy: "already")
  requireAccessibility()
  discard action(w.get(), 0)
  let away = w.get().minimized  # off screen: only that very window will do
  proc arrived(): bool =
    for _ in 0 ..< 20:
      sleep(25)
      let now = getActiveWindowSummary()
      if now.isSome and (now.get().hwnd == int64(target) or
          (not away and allowSamePidModal and now.get().pid == w.get().pid)):
        return true
  if arrived(): return FocusResult(focused: true, strategy: "accessibility")
  when defined(macosx):
    # Accessibility does not see windows on other desktops; the app's Window menu does.
    let chosen = takeString(cu_menu(cint(w.get().pid), cstring("Window\n" & w.get().title)))
    if "chosen" in chosen:
      sleep(600)  # the desktop slides across
      if arrived(): return FocusResult(focused: true, strategy: "window menu")
  FocusResult(focused: false, strategy: "accessibility")

proc ensureForeground*(target: HWND, allowSamePidModal: bool = true): bool =
  ensureForegroundDetailed(target, allowSamePidModal).focused

proc getMonitorsPhysical*(): seq[wctypes.MonitorInfo] {.gcsafe.} = listMonitors()

proc getMonitorByIndex*(monitorIndex: int): Option[wctypes.MonitorInfo] {.gcsafe.} =
  let monitors = listMonitors()
  if monitors.len == 0: return none(wctypes.MonitorInfo)
  if monitorIndex <= 0:
    for m in monitors:
      if m.isPrimary: return some(m)
    return some(monitors[0])
  for m in monitors:
    if m.index == monitorIndex: return some(m)
  none(wctypes.MonitorInfo)

proc moveWindowToRect*(hwnd: HWND, x, y, w, h: int32, focus: bool = true):
    tuple[moved: bool, focusResult: FocusResult, rect: wctypes.Rect] =
  let win = findById(int64(hwnd))
  if win.isNone:
    return (false, FocusResult(focused: false, strategy: "invalid_hwnd"), wctypes.Rect())
  requireAccessibility()
  let ds = displays()
  let a = toLogical(ds, x, y)
  let b = toLogical(ds, x + max(100'i32, w), y + max(100'i32, h))
  let ok = action(win.get(), 4, a.x, a.y, b.x - a.x, b.y - a.y)
  let fr = if focus: ensureForegroundDetailed(hwnd) else: FocusResult(focused: false, strategy: "skipped")
  (ok, fr, getWindowRectPhysical(hwnd))

proc moveWindowToMonitor*(hwnd: HWND, monitorIndex: int = 0, maximize: bool = false, focus: bool = true):
    tuple[moved: bool, focusResult: FocusResult, rect: wctypes.Rect, monitor: wctypes.MonitorInfo] =
  let win = findById(int64(hwnd))
  if win.isNone:
    return (false, FocusResult(focused: false, strategy: "invalid_hwnd"), wctypes.Rect(), wctypes.MonitorInfo())
  let monOpt = getMonitorByIndex(monitorIndex)
  if monOpt.isNone:
    raise newException(ValueError, "Monitor index not found: " & $monitorIndex)
  requireAccessibility()
  let mon = monOpt.get()
  let ds = displays()
  let origin = toLogical(ds, mon.rect.left + mon.rect.width div 2, mon.rect.top + mon.rect.height div 2)
  var vx, vy, vw, vh: cdouble
  cu_visible_frame(origin.x, origin.y, addr vx, addr vy, addr vw, addr vh)
  var w, h: float
  if maximize:
    (w, h) = (float(vw), float(vh))
  else:
    let a = toLogical(ds, win.get().rect.left, win.get().rect.top)
    let b = toLogical(ds, win.get().rect.right - 1, win.get().rect.bottom - 1)
    w = clamp(b.x - a.x, 200.0, max(200.0, vw - 40))
    h = clamp(b.y - a.y, 200.0, max(200.0, vh - 40))
  let moved = action(win.get(), 4, vx + (vw - w) / 2, vy + (vh - h) / 2, w, h)
  let fr = if focus: ensureForegroundDetailed(hwnd) else: FocusResult(focused: false, strategy: "skipped")
  (moved, fr, getWindowRectPhysical(hwnd), mon)

proc controlWindow*(hwnd: HWND, actionName: string): bool =
  let win = findById(int64(hwnd))
  if win.isNone: return false
  requireAccessibility()
  case actionName.toLowerAscii()
  of "maximize": moveWindowToMonitor(hwnd, 0, maximize = true, focus = true).moved
  of "minimize": action(win.get(), 1)
  of "restore": action(win.get(), 2)
  of "close": action(win.get(), 3)
  else: raise newException(ValueError, "Unknown window action: " & actionName)

proc launchApp*(target: string, args: string = "", cwd: string = "",
                allowUncPaths: bool = false): bool {.gcsafe.} =
  if not allowUncPaths and (isUncPathServer(target) or (cwd.len > 0 and isUncPathServer(cwd))):
    raise newException(ValueError, "Network share paths are blocked by security policy (pass --allow-unc-paths to override).")
  # Quotes group words as in a shell, but no shell ever runs. The C side splits on \x1f.
  cu_launch(cstring(target), cstring(parseCmdLine(args).join("\x1f")), cstring(cwd)) != 0

proc focusExisting*(target: string): string =
  ## After opening an app by name: if all its windows are elsewhere, bring one here
  ## so that nobody opens a second one beside it. Returns that window's title.
  let needle = target.strip().toLowerAscii()
  if needle.len == 0 or '/' in needle or "://" in needle: return ""
  sleep(900)
  var away: seq[WindowSummary]
  for w in listAllWindows():
    if w.appName.toLowerAscii() == needle or w.className.toLowerAscii() == needle:
      if not w.minimized: return ""
      away.add(w)
  if away.len > 0 and ensureForegroundDetailed(HWND(away[0].hwnd)).focused: return away[0].title

proc waitForWindow*(titleContains: string, timeoutMs: int = 5000,
                    cancelCheck: WindowCancelCheck = nil): Option[WindowSummary] =
  let deadline = getMonoTime() + initDuration(milliseconds = max(100, timeoutMs))
  while getMonoTime() < deadline:
    if cancelCheck != nil and cancelCheck(): return none(WindowSummary)
    let found = findWindowByFilter(titleContains, offScreen = false)
    if found.isSome: return found
    sleep(60)
  none(WindowSummary)
