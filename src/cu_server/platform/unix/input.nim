## macOS mouse, keyboard and clipboard, with the same surface as the Windows
## input module. Coordinates are desktop pixels.

import std/[math, monotimes, os, strutils, times, unicode]
import ../../[coords, path_engine]
import ./[capture, keymap, shim]

type
  DragResult* = object
    startActual*: tuple[x: int32, y: int32]
    endActual*: tuple[x: int32, y: int32]
    stepsSent*: int
    elapsedMs*: int
    maxSyncWaitMs*: int
    abortedReason*: string

  StrokeExecResult* = object
    strokesDrawn*: int
    pointsSent*: int
    elapsedMs*: int
    maxSyncWaitMs*: int
    endActual*: tuple[x: int32, y: int32]
    abortedReason*: string
    backendUsed*: string

  InputCancelCheck* = proc(): bool {.gcsafe.}

  HeldInputState* = object
    buttons*: seq[string]
    vks*: seq[int32]

var
  gFlags: uint64              ## modifiers currently held by this server
  gButton = -1                ## button currently held, so moves become drags
  gModsHeld: set[0 .. 2]      ## Wayland: which of shift, ctrl, alt we are holding
  gLastClickAt: MonoTime
  gLastClick: tuple[x, y: int32, button: int, count: int]

proc requireInput() =
  when not defined(macosx):
    if onWayland():
      var err = newString(300)
      if cu_wl_ready(cstring(err), cint(err.len)) == 0:
        raise newException(CatchableError, "I can't use the mouse or keyboard: " & $cstring(err))
  if not hasPostEvents() and not hasAccessibility():
    discard cu_permission(1, 1)
    raise permissionError("use the mouse or keyboard", "Accessibility")

proc resolveKeyName*(keyName: string): int32 {.gcsafe.} =
  let k = keyName.strip().toLowerAscii()
  if k.len == 0:
    raise newException(ValueError, "Key name cannot be empty.")
  result = keyCodeFor(k)
  if result < 0:
    raise newException(ValueError, "Unknown key name: " & keyName)

proc parseKeyChord*(chord: string): seq[int32] {.gcsafe.} =
  for part in chord.split('+'):
    if part.strip().len > 0:
      result.add(resolveKeyName(part))
  if result.len == 0:
    raise newException(ValueError, "Empty key chord: " & chord)

proc keyEvent(code: int32, down: bool) =
  let bit = flagFor(code)
  # On Wayland the shell cannot tell our keys from the person's, so never hold the three
  # modifiers of the reset shortcut together: only a person may clear a stop.
  when not defined(macosx):
    if onWayland():
      let kind = case vkForKeyCode(code)
        of 0xA0, 0xA1: 0    # shift
        of 0xA2, 0xA3: 1    # ctrl
        of 0xA4, 0xA5: 2    # alt
        else: -1
      if kind >= 0:
        {.gcsafe.}:
          if not down: gModsHeld.excl(kind)
          elif (gModsHeld + {kind}) == {0, 1, 2}:
            raise newException(CatchableError, "On Wayland I don't press Ctrl, Alt and Shift together: that belongs to your stop keys.")
          else: gModsHeld.incl(kind)
  {.gcsafe.}:
    if down: gFlags = gFlags or bit
    else: gFlags = gFlags and not bit
    cu_key(uint16(code), cint(ord(down)), gFlags)

proc buttonIndex(button: string): int =
  case button.toLowerAscii()
  of "left": 0
  of "right": 1
  of "middle": 2
  else: raise newException(ValueError, "Invalid mouse button: " & button)

proc getCursorPosPhysical*(): tuple[x: int32, y: int32] {.gcsafe.} =
  var x, y: cdouble
  cu_cursor(addr x, addr y)
  toPixel(displays(), x, y)

proc mouseEvent(action, button: int, x, y: int32, clicks: int = 0) =
  let p = toLogical(displays(), x, y)
  {.gcsafe.}:
    cu_mouse(cint(action), cint(button), p.x, p.y, cint(clicks), gFlags)

proc moveCursor*(x, y: int32) =
  requireInput()
  {.gcsafe.}:
    let held = gButton
    mouseEvent(if held >= 0: 3 else: 0, max(0, held), x, y)

proc press(button: int, x, y: int32, clicks: int) =
  mouseEvent(1, button, x, y, clicks)
  {.gcsafe.}: gButton = button

proc release(button: int, x, y: int32, clicks: int) =
  mouseEvent(2, button, x, y, clicks)
  {.gcsafe.}: gButton = -1

proc pressModifiers*(modifiers: openArray[string]): seq[int32] =
  for m in modifiers:
    let code = resolveKeyName(m)
    if code notin result:
      result.add(code)
  if result.len > 0:
    requireInput()
    var held = 0
    try:
      for code in result:
        keyEvent(code, true)
        inc held
    except CatchableError:
      for i in countdown(held - 1, 0): keyEvent(result[i], false)
      raise
    sleep(10)

proc releaseModifiers*(codes: openArray[int32]) =
  for i in countdown(codes.len - 1, 0):
    keyEvent(codes[i], false)

proc mouseDown*(st: var HeldInputState, button: string = "left") =
  requireInput()
  let b = button.toLowerAscii()
  let p = getCursorPosPhysical()
  press(buttonIndex(b), p.x, p.y, 1)
  if b notin st.buttons: st.buttons.add(b)

proc mouseUp*(st: var HeldInputState, button: string = "left") =
  requireInput()
  let b = button.toLowerAscii()
  let p = getCursorPosPhysical()
  release(buttonIndex(b), p.x, p.y, 1)
  let i = st.buttons.find(b)
  if i >= 0: st.buttons.delete(i)

proc keyDown*(st: var HeldInputState, keyName: string) =
  requireInput()
  let code = resolveKeyName(keyName)
  keyEvent(code, true)
  if code notin st.vks: st.vks.add(code)

proc keyUp*(st: var HeldInputState, keyName: string) =
  requireInput()
  let code = resolveKeyName(keyName)
  keyEvent(code, false)
  let i = st.vks.find(code)
  if i >= 0: st.vks.delete(i)

proc releaseAll*(st: var HeldInputState) =
  for i in countdown(st.buttons.len - 1, 0):
    try:
      let p = getCursorPosPhysical()
      release(buttonIndex(st.buttons[i]), p.x, p.y, 1)
    except CatchableError: discard
  for i in countdown(st.vks.len - 1, 0):
    keyEvent(st.vks[i], false)
  st.buttons.setLen(0)
  st.vks.setLen(0)

proc clickAt*(x, y: int32, button: string = "left", doubleClick: bool = false,
              modifiers: openArray[string] = [], holdMs: int = 0, syncUi: bool = true) =
  requireInput()
  let b = buttonIndex(button)
  let held = pressModifiers(modifiers)
  defer: releaseModifiers(held)
  moveCursor(x, y)
  sleep(8)
  # A quick second click on the same spot counts as a double click, as for a person.
  var count = 1
  {.gcsafe.}:
    if gLastClick.button == b and abs(gLastClick.x - x) <= 4 and abs(gLastClick.y - y) <= 4 and
       (getMonoTime() - gLastClickAt).inMilliseconds < 400:
      count = gLastClick.count + 1
  for i in 0 ..< (if doubleClick: 2 else: 1):
    let n = count + i
    press(b, x, y, n)
    if holdMs > 0: sleep(holdMs)
    release(b, x, y, n)
    if doubleClick and i == 0: sleep(40)
  {.gcsafe.}:
    gLastClick = (x, y, b, count + ord(doubleClick))
    gLastClickAt = getMonoTime()

proc computeDragSteps*(x1, y1, x2, y2: int32, durationMs: int, requestedSteps: int = 0): int =
  if requestedSteps > 0: return requestedSteps
  let dist = hypot(float(x2 - x1), float(y2 - y1))
  clamp(max(int(ceil(dist / 20.0)), max(1, durationMs div 15)), 12, 120)

proc dragBetweenDetailed*(x1, y1, x2, y2: int32, button: string = "left",
                          steps: int = 0, durationMs: int = 300,
                          hoverSettleMs: int = 20, holdMs: int = 60,
                          releaseDelayMs: int = 40,
                          modifiers: openArray[string] = [],
                          takeoverThresholdPx: int = 0,
                          cancelCheck: InputCancelCheck = nil): DragResult =
  requireInput()
  let b = buttonIndex(button)
  let held = pressModifiers(modifiers)
  defer: releaseModifiers(held)
  let t0 = getMonoTime()
  moveCursor(x1, y1)
  sleep(max(8, hoverSettleMs))
  result.startActual = getCursorPosPhysical()
  result.endActual = result.startActual
  if cancelCheck != nil and cancelCheck():
    result.abortedReason = "cancelled_or_failsafe"
    return
  var cur = (x: x1, y: y1)
  press(b, x1, y1, 1)
  try:
    sleep(max(0, holdMs))
    let total = computeDragSteps(x1, y1, x2, y2, durationMs, steps)
    let stepMs = max(4, durationMs div total)
    for i in 1 .. total:
      if cancelCheck != nil and cancelCheck():
        result.abortedReason = "cancelled_or_failsafe"
        break
      let u = float(i) / float(total)
      let f = u * u * (3.0 - 2.0 * u)
      cur = (x: x1 + int32(round(float(x2 - x1) * f)), y: y1 + int32(round(float(y2 - y1) * f)))
      moveCursor(cur.x, cur.y)
      inc result.stepsSent
      sleep(stepMs)
      if takeoverThresholdPx > 0 and i >= 3 and i mod 6 == 0:
        let at = getCursorPosPhysical()
        if hypot(float(at.x - cur.x), float(at.y - cur.y)) > float(takeoverThresholdPx):
          result.abortedReason = "human_override"
          break
    if result.abortedReason.len == 0:
      sleep(max(0, releaseDelayMs))
  finally:
    release(b, cur.x, cur.y, 1)
    result.endActual = cur
    result.elapsedMs = int((getMonoTime() - t0).inMilliseconds)

proc dragBetween*(x1, y1, x2, y2: int32, button: string = "left", steps: int = 0,
                  durationMs: int = 300, modifiers: openArray[string] = []) =
  discard dragBetweenDetailed(x1, y1, x2, y2, button, steps = steps, durationMs = durationMs, modifiers = modifiers)

proc drawPolylines*(polylines: openArray[Polyline], button: string = "left",
                    modifiers: openArray[string] = [], speedPxPerSec: float64 = 1200.0,
                    nocoalesce: bool = true, downSettleMs: int = 15, upSettleMs: int = 20,
                    strokeGapMs: int = 25, syncEvery: int = 0, takeoverThresholdPx: int = 45,
                    backend: string = "mouse", pressureStart: int32 = 768,
                    pressureEnd: int32 = 768, tiltX: int32 = 0, tiltY: int32 = 0,
                    cancelCheck: InputCancelCheck = nil): StrokeExecResult =
  if backend.toLowerAscii() == "pen":
    raise newException(ValueError, "Pen pressure input is only available on Windows. Use backend \"mouse\".")
  result.backendUsed = "mouse"
  if polylines.len == 0:
    result.endActual = getCursorPosPhysical()
    return
  requireInput()
  let b = buttonIndex(button)
  let held = pressModifiers(modifiers)
  defer: releaseModifiers(held)
  let tAll = getMonoTime()
  for sIdx, pl in polylines:
    if cancelCheck != nil and cancelCheck():
      result.abortedReason = "cancelled_or_failsafe"
      break
    let pts = toPixelPoints(pl.points)
    if pts.len == 0: continue
    var floats = newSeqOfCap[path_engine.PointF](pts.len)
    for p in pts: floats.add(path_engine.pt(float64(p.x), float64(p.y)))
    let sched = computeScheduleMs(floats, speedPxPerSec)
    moveCursor(pts[0].x, pts[0].y)
    sleep(max(4, downSettleMs))
    var cur = (x: pts[0].x, y: pts[0].y)
    press(b, cur.x, cur.y, 1)
    inc result.pointsSent
    try:
      sleep(max(0, downSettleMs))
      let tStroke = getMonoTime()
      for i in 1 ..< pts.len:
        if cancelCheck != nil and cancelCheck():
          result.abortedReason = "cancelled_or_failsafe"
          break
        while sched[i] - float((getMonoTime() - tStroke).inMicroseconds) / 1000.0 >= 1.5:
          sleep(1)
        cur = (x: pts[i].x, y: pts[i].y)
        moveCursor(cur.x, cur.y)
        inc result.pointsSent
        if takeoverThresholdPx > 0 and i >= 3 and i mod 8 == 0:
          let at = getCursorPosPhysical()
          if hypot(float(at.x - cur.x), float(at.y - cur.y)) > float(takeoverThresholdPx):
            result.abortedReason = "human_override"
            break
      if result.abortedReason.len == 0: sleep(max(0, upSettleMs))
    finally:
      release(b, cur.x, cur.y, 1)
    if result.abortedReason.len > 0: break
    inc result.strokesDrawn
    if sIdx + 1 < polylines.len and strokeGapMs > 0: sleep(strokeGapMs)
  result.elapsedMs = int((getMonoTime() - tAll).inMilliseconds)
  result.endActual = getCursorPosPhysical()

proc scrollAt*(x, y: int32, deltaY: int32 = 0, deltaX: int32 = 0, modifiers: openArray[string] = []) =
  requireInput()
  let held = pressModifiers(modifiers)
  defer: releaseModifiers(held)
  moveCursor(x, y)
  sleep(10)
  # One unit is a wheel notch, as on Windows (positive delta_y scrolls up).
  let ny = if deltaY == 0: 0'i32 else: int32(sgn(deltaY) * max(1, abs(deltaY) div (if abs(deltaY) >= 120: 40 else: 1)))
  let nx = if deltaX == 0: 0'i32 else: int32(sgn(deltaX) * max(1, abs(deltaX) div (if abs(deltaX) >= 120: 40 else: 1)))
  {.gcsafe.}:
    cu_scroll(cint(ny), cint(-nx), gFlags)

proc pressChord*(chord: string, holdMs: int = 0) =
  requireInput()
  let codes = parseKeyChord(chord)
  var held = 0
  try:
    for code in codes:
      keyEvent(code, true)
      inc held
      sleep(4)
    if holdMs > 0: sleep(holdMs)
  finally:   # a refused or failed key must not leave the earlier ones down
    for i in countdown(held - 1, 0):
      keyEvent(codes[i], false)
      sleep(2)
  when defined(macosx):
    # Command shortcuts run through the app's menu, which can lag behind the next key:
    # browsers were seen deleting before "select all" had happened.
    if codes.len > 1 and (55'i32 in codes or 54'i32 in codes): sleep(120)

proc typeUnicodeText*(text: string, delayMs: int = 0, cancelCheck: InputCancelCheck = nil) =
  if text.len == 0: return
  requireInput()
  when not defined(macosx):
    if onWayland() and cu_wl_can_paste() == 0:
      for r in runes(text):
        if int(r) >= 0x80:   # GNOME would drop it without saying
          raise newException(CatchableError, "I can only type plain English characters here, because this desktop does not share its clipboard.")
  var chunk: seq[uint16]
  template flush() =
    if chunk.len > 0:
      cu_unicode(addr chunk[0], cint(chunk.len))
      chunk.setLen(0)
      sleep(max(3, delayMs))
      if cancelCheck != nil and cancelCheck(): return
  for r in runes(text):
    let c = int(r)
    if c == 13: continue
    if c == 10 or c == 9:
      flush()
      pressChord(if c == 10: "enter" else: "tab")
      continue
    if c > 0xFFFF:
      let v = c - 0x10000
      chunk.add(uint16(0xD800 + (v shr 10)))
      chunk.add(uint16(0xDC00 + (v and 0x3FF)))
    else:
      chunk.add(uint16(c))
    if chunk.len >= 18 or delayMs > 0: flush()
  flush()

proc clipboardGetText*(): string {.gcsafe.} =
  when not defined(macosx):
    if onWayland():
      var err = newString(300)
      let text = cu_wl_clipboard_get(cstring(err), cint(err.len))
      if text == nil: raise newException(CatchableError, "I can't read the clipboard: " & $cstring(err))
      return takeString(text)
  takeString(cu_clipboard_get())

proc clipboardSetText*(text: string) {.gcsafe.} =
  when not defined(macosx):
    if onWayland():
      var err = newString(300)
      if cu_wl_clipboard_set(cstring(text), cstring(err), cint(err.len)) == 0:
        raise newException(CatchableError, "I can't write the clipboard: " & $cstring(err))
      return
  if cu_clipboard_set(cstring(text)) == 0:
    raise newException(OSError, "Failed to write the clipboard.")

proc isPenInjectionAvailable*(): bool = false
proc closePenDevice*() = discard
