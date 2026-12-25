## macOS screen capture (ScreenCaptureKit) with the same surface as nim-wincap's
## session and monitor API, in desktop pixel coordinates.

import std/[monotimes, options, os, times]
import nim_wincap/[types, resize, diff, annotate, encode_webp]
import ../../coords
import ./shim

type
  SettleResult* = object
    settled*: bool
    elapsedMs*: int
    diff*: DiffResult
    frame*: Frame

  CaptureSession* = object
    targetRect*: Rect
    preferBackend*: CaptureBackend

proc displays*(): seq[Display] {.gcsafe.} =
  var raw: array[16, CuDisplay]
  let n = cu_displays(addr raw[0], 16)
  for i in 0 ..< n:
    let r = raw[i]
    result.add(Display(id: r.id, px: r.x, py: r.y, pw: r.w, ph: r.h, scale: r.scale, isPrimary: r.isMain != 0))
  layoutDisplays(result)

proc pixelRect(d: Display): Rect =
  Rect(left: d.x, top: d.y, right: d.x + d.w, bottom: d.y + d.h)

proc listMonitors*(): seq[MonitorInfo] {.gcsafe.} =
  for d in displays():
    result.add(MonitorInfo(index: result.len + 1, rect: pixelRect(d), isPrimary: d.isPrimary,
                           deviceName: "display-" & $d.id))

proc primaryMonitor*(): MonitorInfo {.gcsafe.} =
  let ms = listMonitors()
  for m in ms:
    if m.isPrimary: return m
  if ms.len > 0: return ms[0]
  requireDesktop("see the screen")
  raise newException(WincapError, "No active display (is the screen asleep or locked?).")

proc enableDpiAwareness*() = discard

proc initCaptureSession*(targetRect: Rect = primaryMonitor().rect,
                         preferBackend: CaptureBackend = cbAuto): CaptureSession =
  CaptureSession(targetRect: targetRect, preferBackend: preferBackend)

proc close*(s: var CaptureSession) = discard

proc grabFrame*(s: var CaptureSession, region: Rect = s.targetRect,
                timeoutMs: uint32 = 50, maxWidth: int = 0): Frame =
  if not hasScreenRecording():
    discard cu_permission(0, 1)   # asks macOS to show its own prompt
    raise permissionError("see your screen", "Screen & System Audio Recording")
  let w = int(region.width)
  let h = int(region.height)
  if w <= 0 or h <= 0:
    raise newException(WincapError, "Capture region is empty.")
  result = Frame(width: w, height: h, bgra: newSeq[uint8](w * h * 4), origin: region)
  var covered = false
  for d in displays():
    let part = intersect(region, pixelRect(d))
    if part.isEmpty: continue
    let pw = int(part.width)
    let ph = int(part.height)
    var buf = newSeq[uint8](pw * ph * 4)
    var err = newString(200)
    let rc = cu_capture(d.id, float(part.left - d.x) / d.scale, float(part.top - d.y) / d.scale,
                        float(pw) / d.scale, float(ph) / d.scale, cint(pw), cint(ph),
                        addr buf[0], cstring(err), cint(err.len))
    if rc != 0:
      raise newException(WincapError, "Screen capture failed: " & $cstring(err))
    covered = true
    for row in 0 ..< ph:
      let dst = ((int(part.top - region.top) + row) * w + int(part.left - region.left)) * 4
      copyMem(addr result.bgra[dst], addr buf[row * pw * 4], pw * 4)
  if not covered:
    raise newException(WincapError, "Capture region is outside every display.")
  if maxWidth > 0 and result.width > maxWidth:
    result = downscaleFrame(result, maxWidth)

proc encodeFrame*(frame: Frame, format: ImageFormat = ifJpeg, quality: int = 78): EncodedImage =
  case format
  of ifWebpLossless: encodeWebpFrame(frame, lossless = true, quality = quality)
  of ifWebpLossy: encodeWebpFrame(frame, lossless = false, quality = quality)
  of ifJpeg, ifPng:
    var p: ptr uint8
    var n: csize_t
    if frame.bgra.len == 0 or cu_encode(unsafeAddr frame.bgra[0], cint(frame.width), cint(frame.height),
                                        cint(ord(format == ifJpeg)), cint(quality), addr p, addr n) != 0:
      raise newException(WincapError, "Image encoding failed.")
    var data = newSeq[uint8](int(n))
    copyMem(addr data[0], p, int(n))
    cu_free(p)
    EncodedImage(data: data, format: format, mimeType: mimeTypeFor(format),
                 width: frame.width, height: frame.height)

proc encodeExistingFrame*(raw: Frame, maxWidth: int = 1280, format: ImageFormat = ifJpeg,
                          quality: int = 78, annotate: AnnotateOptions = defaultAnnotateOptions(),
                          startTime: MonoTime = getMonoTime()): CaptureResult =
  let scaled = if maxWidth > 0 and raw.width > maxWidth: downscaleFrame(raw, maxWidth) else: raw
  let marked =
    if annotate.drawGrid or annotate.clickPos.isSome or annotate.cursorPos.isSome:
      annotateFrame(scaled, annotate)
    else: scaled
  let enc = encodeFrame(marked, format, quality)
  CaptureResult(frame: marked, encoded: enc,
                elapsedMs: int(inMilliseconds(getMonoTime() - startTime)),
                dirtyRectCount: raw.dirtyRects.len)

proc captureAndEncode*(s: var CaptureSession, region: Rect = s.targetRect, maxWidth: int = 1280,
                       format: ImageFormat = ifJpeg, quality: int = 78,
                       annotate: AnnotateOptions = defaultAnnotateOptions(),
                       timeoutMs: uint32 = 50): CaptureResult =
  let t0 = getMonoTime()
  encodeExistingFrame(s.grabFrame(region, maxWidth = maxWidth), maxWidth, format, quality, annotate, t0)

proc waitForSettle*(s: var CaptureSession, region: Rect = s.targetRect,
                    baseline: Option[Frame] = none(Frame), minWaitMs: int = 40,
                    pollMs: int = 45, maxWaitMs: int = 700, maxWidth: int = 0,
                    roi: Option[Rect] = none(Rect)): SettleResult =
  let t0 = getMonoTime()
  if minWaitMs > 0: sleep(minWaitMs)
  let deadline = t0 + initDuration(milliseconds = max(0, maxWaitMs))
  var prev = s.grabFrame(region, maxWidth = maxWidth)
  var settled = false
  var changedAny = false
  while getMonoTime() < deadline:
    sleep(max(15, pollMs))
    let curr = s.grabFrame(region, maxWidth = maxWidth)
    let step = diffFrames(prev, curr, roi = roi)
    prev = curr
    if step.changed:
      changedAny = true
    else:
      settled = true
      break
  let final =
    if baseline.isSome: diffFrames(baseline.get(), prev, roi = roi)
    else: DiffResult(changed: changedAny, changedBbox: none(Rect))
  SettleResult(settled: settled, elapsedMs: int(inMilliseconds(getMonoTime() - t0)), diff: final, frame: prev)
