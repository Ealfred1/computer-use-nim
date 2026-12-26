## macOS emergency stop, mouse-shake takeover and global hotkeys, with the same
## surface as the Windows failsafe. A listen-only event tap on its own thread
## sees only what a person does: events this server injects are ignored.

import std/[atomics, json, locks, monotimes, os, times]
import ../../[coords, hotkeys, shake_detector]
import ./[capture, keymap, shim]

const CornerThresholdPx = 2'i32

type
  FailsafeCancelFn* = proc() {.gcsafe, raises: [].}
  FailsafeHotkeyFn* = proc(ev: HotkeyEvent) {.gcsafe, raises: [].}

  FailsafeTripReason* = enum
    ftrNone = "none"
    ftrHotkey = "hotkey"
    ftrCorner = "corner"
    ftrMouseShake = "mouse_shake"
    ftrManual = "manual"

  Shared = object
    tripped, tripReason, eventSeq, tapState: Atomic[int32]   # tapState 1 ok, -1 failed
    stopping: cint
    dirty: Atomic[int32]
    onTrip: FailsafeCancelFn
    onHotkey: FailsafeHotkeyFn
    cfgLock: Lock
    shakeCfg: ShakeConfig
    lastShake: ShakeEvent
    bindingsLen: int
    bindingsBuf: array[4096, char]
    # owned by the tap thread
    det: ShakeDetector
    matcher: HotkeyMatcher

  FailsafeObj* = object
    shared: ptr Shared
    thread: Thread[ptr Shared]
    threadStarted: bool
    cornerEnabled*: bool
    bindingsLock: Lock
    bindingsCache: seq[HotkeyBinding]

  Failsafe* = ref FailsafeObj

proc tripShared(s: ptr Shared, reason: FailsafeTripReason) {.gcsafe, raises: [].} =
  s.tripReason.store(int32(ord(reason)))
  let prev = s.tripped.exchange(1)
  discard s.eventSeq.fetchAdd(1)
  if s.onTrip != nil and (prev == 0 or reason == ftrHotkey):
    s.onTrip()

proc isCornerPosition*(x, y: int32, virtualLeft: int32 = 0, virtualTop: int32 = 0): bool {.inline, gcsafe.} =
  x >= (virtualLeft - CornerThresholdPx) and x <= (virtualLeft + CornerThresholdPx) and
    y >= (virtualTop - CornerThresholdPx) and y <= (virtualTop + CornerThresholdPx)

proc writeBindingsLocked(s: ptr Shared, bindings: openArray[HotkeyBinding]) {.gcsafe.} =
  let raw = $bindings.toJson()
  s.bindingsLen = min(raw.len, s.bindingsBuf.len)
  if s.bindingsLen > 0:
    copyMem(addr s.bindingsBuf[0], unsafeAddr raw[0], s.bindingsLen)

proc reload(s: ptr Shared) {.gcsafe.} =
  var shake: ShakeConfig
  var raw = ""
  {.gcsafe.}:
    withLock s.cfgLock:
      shake = s.shakeCfg
      raw = newString(s.bindingsLen)
      if raw.len > 0: copyMem(addr raw[0], addr s.bindingsBuf[0], raw.len)
  s.det.setConfig(shake)
  if raw.len > 0:
    try: s.matcher.setBindings(parseHotkeyConfigJson(parseJson(raw)))
    except CatchableError: discard

proc onTapEvent(ctx: pointer, kind, code, dx, dy: cint, x, y: cdouble) {.cdecl, gcsafe, raises: [].} =
  let s = cast[ptr Shared](ctx)
  try:
    if s.dirty.exchange(0) != 0: reload(s)
    let nowMs = getMonoTime().ticks div 1_000_000
    if kind == 3:
      let ev = s.det.feedDelta(int32(dx), int32(dy), nowMs)
      if ev.triggered:
        {.gcsafe.}:
          withLock s.cfgLock: s.lastShake = ev
        tripShared(s, ftrMouseShake)
      return
    case kind   # GNOME Wayland: the shell reports the stop keys themselves
    of 4:
      tripShared(s, ftrHotkey)
      return
    of 5:
      s.tripped.store(0)
      s.tripReason.store(int32(ord(ftrNone)))
      discard s.eventSeq.fetchAdd(1)
      return
    of 6, 7:
      s.tapState.store(if kind == 7: 1'i32 else: -1'i32)
      return
    else: discard
    let vk = vkForKeyCode(int32(code))
    if vk == 0: return
    for ev in s.matcher.processKeyEvent(vk, kind == 1, nowMs):
      discard s.eventSeq.fetchAdd(1)
      if ev.action == "failsafe_trip" and ev.kind in {heTriggered, hePressed}:
        tripShared(s, ftrHotkey)
      elif ev.action == "failsafe_reset" and ev.kind in {heTriggered, hePressed}:
        s.tripped.store(0)
        s.tripReason.store(int32(ord(ftrNone)))
      if s.onHotkey != nil: s.onHotkey(ev)
  except Exception:
    discard

proc onTapReady(ctx: pointer, ok: cint) {.cdecl, gcsafe, raises: [].} =
  cast[ptr Shared](ctx).tapState.store(if ok != 0: 1'i32 else: -1'i32)

proc tapThread(s: ptr Shared) {.thread.} =
  s.det = initShakeDetector(defaultShakeConfig())
  s.matcher = initHotkeyMatcher(defaultHotkeyBindings())
  reload(s)
  cu_run_tap(onTapEvent, onTapReady, s, addr s.stopping)
  # Free what this thread allocated before it ends; freeing it from another thread crashes.
  reset(s.det)
  reset(s.matcher)

proc newFailsafe*(startHotkeyThread: bool = true, cornerEnabled: bool = true,
                  onTrip: FailsafeCancelFn = nil,
                  shakeConfig: ShakeConfig = defaultShakeConfig(),
                  bindings: seq[HotkeyBinding] = defaultHotkeyBindings(),
                  onHotkey: FailsafeHotkeyFn = nil): Failsafe =
  let s = createShared(Shared)
  initLock(s.cfgLock)
  s.onTrip = onTrip
  s.onHotkey = onHotkey
  s.shakeCfg = sanitizeShakeConfig(shakeConfig)
  withLock s.cfgLock:
    writeBindingsLocked(s, bindings)
  result = Failsafe(shared: s, cornerEnabled: cornerEnabled, bindingsCache: bindings)
  initLock(result.bindingsLock)
  if startHotkeyThread:
    if not hasListenEvents() and not hasAccessibility():
      discard cu_permission(3, 1)
    result.threadStarted = true
    createThread(result.thread, tapThread, s)
    for _ in 0 ..< 200:
      if s.tapState.load() != 0: break
      sleep(10)

proc isTripped*(fs: Failsafe): bool {.gcsafe.} =
  fs != nil and fs.shared != nil and fs.shared.tripped.load() != 0

proc getTripReason*(fs: Failsafe): FailsafeTripReason {.gcsafe.} =
  if fs == nil or fs.shared == nil: return ftrNone
  let raw = fs.shared.tripReason.load()
  if raw >= ord(low(FailsafeTripReason)) and raw <= ord(high(FailsafeTripReason)):
    FailsafeTripReason(raw)
  else: ftrNone

proc hotkeyRegistered*(fs: Failsafe): bool {.gcsafe.} =
  fs != nil and fs.shared != nil and fs.shared.tapState.load() == 1
proc rawInputShakeActive*(fs: Failsafe): bool {.gcsafe.} = hotkeyRegistered(fs)
proc keyboardHookActive*(fs: Failsafe): bool {.gcsafe.} = hotkeyRegistered(fs)

proc getEventSeq*(fs: Failsafe): int32 {.gcsafe.} =
  if fs == nil or fs.shared == nil: 0'i32 else: fs.shared.eventSeq.load()

proc getShakeConfig*(fs: Failsafe): ShakeConfig {.gcsafe.} =
  if fs == nil or fs.shared == nil: return defaultShakeConfig()
  {.gcsafe.}:
    withLock fs.shared.cfgLock: result = fs.shared.shakeCfg

proc getLastShakeEvent*(fs: Failsafe): ShakeEvent {.gcsafe.} =
  if fs == nil or fs.shared == nil: return ShakeEvent()
  {.gcsafe.}:
    withLock fs.shared.cfgLock: result = fs.shared.lastShake

proc getHotkeyBindings*(fs: Failsafe): seq[HotkeyBinding] {.gcsafe.} =
  if fs == nil: return defaultHotkeyBindings()
  {.gcsafe.}:
    withLock fs.bindingsLock: result = fs.bindingsCache

proc updateShakeConfig*(fs: Failsafe, cfg: ShakeConfig) {.gcsafe.} =
  if fs == nil or fs.shared == nil: return
  {.gcsafe.}:
    withLock fs.shared.cfgLock: fs.shared.shakeCfg = sanitizeShakeConfig(cfg)
  fs.shared.dirty.store(1)

proc updateHotkeyBindings*(fs: Failsafe, bindings: seq[HotkeyBinding]) {.gcsafe.} =
  if fs == nil or fs.shared == nil: return
  {.gcsafe.}:
    withLock fs.bindingsLock: fs.bindingsCache = bindings
    withLock fs.shared.cfgLock: writeBindingsLocked(fs.shared, bindings)
  fs.shared.dirty.store(1)

proc trip*(fs: Failsafe, reason: FailsafeTripReason = ftrManual) {.gcsafe.} =
  if fs != nil and fs.shared != nil: tripShared(fs.shared, reason)

proc reset*(fs: Failsafe) {.gcsafe.} =
  if fs != nil and fs.shared != nil:
    fs.shared.tripped.store(0)
    fs.shared.tripReason.store(int32(ord(ftrNone)))
    discard fs.shared.eventSeq.fetchAdd(1)

proc checkStopped*(fs: Failsafe) {.gcsafe.} =
  ## Refuse while a person's stop is in force. On its own this is enough for tools
  ## that never touch the screen, mouse or keyboard (the Office file tools).
  if fs == nil: return
  if fs.isTripped:
    case fs.getTripReason()
    of ftrMouseShake:
      raise newException(CatchableError, "Human takeover triggered by violent left-right mouse shake. Yield control and wait for reset_failsafe.")
    of ftrHotkey:
      raise newException(CatchableError, "Emergency failsafe hotkey pressed. Call reset_failsafe to resume.")
    of ftrCorner:
      raise newException(CatchableError, "Emergency corner failsafe is tripped. Call reset_failsafe to resume.")
    else:
      raise newException(CatchableError, "Emergency failsafe is tripped. Call reset_failsafe to resume.")

proc checkAndGuard*(fs: Failsafe) {.gcsafe.} =
  if fs == nil: return
  # Nothing may change the computer while a person has no way to stop it.
  if fs.threadStarted and fs.shared.tapState.load() != 1:
    raise permissionError("listen for your stop keys, so I won't touch anything", "Input Monitoring")
  fs.checkStopped()
  if fs.cornerEnabled:
    var x, y: cdouble
    cu_cursor(addr x, addr y)
    let ds = displays()
    if ds.len == 0: return
    var left, top = high(int32)
    for d in ds:
      left = min(left, d.x)
      top = min(top, d.y)
    let p = toPixel(ds, x, y)
    if isCornerPosition(p.x, p.y, left, top):
      fs.trip(ftrCorner)
      raise newException(CatchableError, "Emergency corner failsafe triggered at virtual top-left (" & $p.x & "," & $p.y & "). Call reset_failsafe to resume.")

proc close*(fs: Failsafe) =
  if fs == nil or fs.shared == nil: return
  atomicStoreN(addr fs.shared.stopping, 1.cint, ATOMIC_SEQ_CST)
  if fs.threadStarted:
    joinThread(fs.thread)
    fs.threadStarted = false
  deinitLock(fs.shared.cfgLock)
  deallocShared(fs.shared)
  fs.shared = nil
  deinitLock(fs.bindingsLock)
