## Nim side of the per-system C shim (../macos/shim.m or ../linux/shim.c).

import std/os

when defined(macosx):
  {.passL: "-framework AppKit -framework ApplicationServices -framework ImageIO -framework ScreenCaptureKit -framework IOKit -framework CoreFoundation -framework CoreAudio -framework Carbon".}
  {.compile(currentSourcePath().parentDir.parentDir / "macos" / "shim.m", "-fobjc-arc -mmacosx-version-min=14.0").}
else:
  const
    pkgs = "x11 xtst xi xrandr libpng libturbojpeg atspi-2 gobject-2.0 gio-2.0 gio-unix-2.0 libpipewire-0.3"
    testFlag = when defined(cuTestXtestIsHuman): " -DCU_TEST_XTEST_IS_HUMAN" else: ""
  when defined(cuGenerateOnly):   # only writing C here; another machine compiles it
    {.compile(currentSourcePath().parentDir.parentDir / "linux" / "shim.c", testFlag).}
    {.compile: currentSourcePath().parentDir.parentDir / "linux" / "wayland.c".}
  else:
    {.passL: gorge("pkg-config --libs " & pkgs).}
    {.compile(currentSourcePath().parentDir.parentDir / "linux" / "shim.c", gorge("pkg-config --cflags " & pkgs) & testFlag).}
    {.compile(currentSourcePath().parentDir.parentDir / "linux" / "wayland.c", gorge("pkg-config --cflags " & pkgs)).}

type
  CuDisplay* {.bycopy.} = object
    id*: uint32
    x*, y*, w*, h*, scale*: cdouble
    isMain*: int32

  CuTapFn* = proc(ctx: pointer, kind, code, dx, dy: cint, x, y: cdouble) {.cdecl, gcsafe, raises: [].}
  CuReadyFn* = proc(ctx: pointer, ok: cint) {.cdecl, gcsafe, raises: [].}

{.push importc, cdecl, gcsafe, raises: [].}
proc cu_free*(p: pointer)
when not defined(macosx):
  proc cu_wayland*(): cint
  proc cu_wl_ready*(err: cstring, errLen: cint): cint
  proc cu_wl_paste_failed*(): cint
proc cu_permission*(kind, request: cint): cint
proc cu_displays*(outp: ptr CuDisplay, max: cint): cint
proc cu_capture*(displayId: uint32, x, y, w, h: cdouble, wPx, hPx: cint, outp: ptr uint8, err: cstring, errLen: cint): cint
proc cu_encode*(bgra: ptr uint8, w, h, jpeg, quality: cint, outp: ptr ptr uint8, outLen: ptr csize_t): cint
proc cu_cursor*(x, y: ptr cdouble)
proc cu_mouse*(action, button: cint, x, y: cdouble, clickCount: cint, flags: uint64)
proc cu_scroll*(dy, dx: cint, flags: uint64)
proc cu_key*(code: uint16, down: cint, flags: uint64)
proc cu_unicode*(units: ptr uint16, n: cint)
proc cu_clipboard_get*(): cstring
proc cu_clipboard_set*(text: cstring): cint
proc cu_windows*(onlyOnScreen: cint): cstring
proc cu_front_pid*(): cint
when defined(macosx):
  proc cu_main_window*(pid: cint): uint32
  proc cu_menu*(pid: cint, path: cstring): cstring
  proc cu_menubar_extras*(): cstring
  proc cu_selected_text*(): cstring
  proc cu_osascript*(script, args: cstring, seconds: cint): cstring
  proc cu_sound_playing*(ignorePid: cint): cint
  proc cu_media_key*(key: cint)
  proc cu_sliders*(pid: cint): cstring
  proc cu_slider_set*(index: cint, fraction: cdouble): cdouble
proc cu_window_action*(pid: cint, wid: uint32, action: cint, x, y, w, h: cdouble): cint
proc cu_visible_frame*(x, y: cdouble, ox, oy, ow, oh: ptr cdouble)
proc cu_launch*(target, args, cwd: cstring): cint
proc cu_notice*(title, body: cstring, seconds: cdouble)
proc cu_run_tap*(fn: CuTapFn, ready: CuReadyFn, ctx: pointer, stopping: ptr cint)
proc cu_ax_snapshot*(pid: cint, wid: uint32, maxDepth, maxVisit: cint): cstring
proc cu_ax_release*(snap: int64)
proc cu_ax_info*(snap: int64, index: cint): cstring
proc cu_ax_perform*(snap: int64, index: cint, action: cstring): cint
proc cu_ax_set_string*(snap: int64, index: cint, attr, value: cstring): cint
proc cu_ax_set_bool*(snap: int64, index: cint, attr: cstring, value: cint): cint
proc cu_ax_scroll*(snap: int64, index, axis: cint, value: cdouble): cdouble
{.pop.}

proc takeString*(p: cstring): string {.gcsafe.} =
  if p != nil:
    result = $p
    cu_free(cast[pointer](p))

proc permissionError*(what, pane: string): ref CatchableError =
  when defined(macosx):
    newException(CatchableError, "I can't " & what & " yet: macOS has not allowed it. Turn it on for the app that runs me under " &
      "System Settings > Privacy & Security > " & pane & ", then quit and reopen that app. Only you can switch this on.")
  else:
    newException(CatchableError, "I can't " & what & ": I need an X11 desktop session and can't find one. " &
      "Start me inside your desktop (DISPLAY set); at the login screen choose an \"Xorg\" session, because Wayland is not supported yet.")

proc onWayland*(): bool {.gcsafe.} =
  when defined(macosx): false
  else: cu_wayland() != 0

proc waylandError*(what: string): ref CatchableError =
  newException(CatchableError, "I can't " & what & " on Wayland yet. Log in with an \"Xorg\" session for that.")

proc hasScreenRecording*(): bool = cu_permission(0, 0) != 0
proc hasAccessibility*(): bool = cu_permission(1, 0) != 0
proc hasPostEvents*(): bool = cu_permission(2, 0) != 0
proc hasListenEvents*(): bool = cu_permission(3, 0) != 0

proc requireDesktop*(what: string) =
  ## Linux has no permissions to grant, only an X11 session that is there or isn't.
  when not defined(macosx):
    if onWayland(): raise waylandError(what)
    if cu_permission(0, 0) == 0: raise permissionError(what, "")
