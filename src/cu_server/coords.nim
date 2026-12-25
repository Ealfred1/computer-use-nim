## One coordinate contract for every system: tools speak "desktop pixels".
## Some systems (macOS) place input and windows in logical points, so this maps
## between the two. Monitors are laid out edge to edge in pixel space with the
## primary at (0, 0). Pure maths, no allocation per conversion.

import std/math

type
  Display* = object
    id*: uint32
    px*, py*, pw*, ph*: float   ## logical rect (points)
    scale*: float               ## pixels per point
    isPrimary*: bool
    x*, y*, w*, h*: int32       ## pixel rect, filled by layoutDisplays

proc layoutDisplays*(ds: var seq[Display]) =
  if ds.len == 0: return
  var placed = newSeq[bool](ds.len)
  var start = 0
  for i, d in ds:
    if d.isPrimary: start = i
  for i in 0 ..< ds.len:
    ds[i].w = int32(round(ds[i].pw * ds[i].scale))
    ds[i].h = int32(round(ds[i].ph * ds[i].scale))
  ds[start].x = 0
  ds[start].y = 0
  placed[start] = true
  var queue = @[start]
  var head = 0
  while head < queue.len:
    let a = ds[queue[head]]
    inc head
    for i in 0 ..< ds.len:
      if placed[i]: continue
      let b = ds[i]
      let shiftY = int32(round((b.py - a.py) * a.scale))
      let shiftX = int32(round((b.px - a.px) * a.scale))
      let overlapY = b.py < a.py + a.ph and a.py < b.py + b.ph
      let overlapX = b.px < a.px + a.pw and a.px < b.px + b.pw
      if overlapY and abs(b.px - (a.px + a.pw)) < 1:
        ds[i].x = a.x + a.w; ds[i].y = a.y + shiftY
      elif overlapY and abs(a.px - (b.px + b.pw)) < 1:
        ds[i].x = a.x - b.w; ds[i].y = a.y + shiftY
      elif overlapX and abs(b.py - (a.py + a.ph)) < 1:
        ds[i].y = a.y + a.h; ds[i].x = a.x + shiftX
      elif overlapX and abs(a.py - (b.py + b.ph)) < 1:
        ds[i].y = a.y - b.h; ds[i].x = a.x + shiftX
      else:
        continue
      placed[i] = true
      queue.add(i)
  for i in 0 ..< ds.len:
    if not placed[i]:   # corner-only contact: scale its own origin
      ds[i].x = int32(round(ds[i].px * ds[i].scale))
      ds[i].y = int32(round(ds[i].py * ds[i].scale))

proc nearest(ds: openArray[Display], x, y: float, logical: bool): int =
  var best = Inf
  for i, d in ds:
    let (l, t, w, h) =
      if logical: (d.px, d.py, d.pw, d.ph)
      else: (float(d.x), float(d.y), float(d.w), float(d.h))
    if x >= l and x < l + w and y >= t and y < t + h: return i
    let dx = max(0.0, max(l - x, x - (l + w)))
    let dy = max(0.0, max(t - y, y - (t + h)))
    let dist = dx * dx + dy * dy
    if dist < best:
      best = dist
      result = i

proc toLogical*(ds: openArray[Display], x, y: int32): tuple[x, y: float] =
  if ds.len == 0: return (float(x), float(y))
  let d = ds[nearest(ds, float(x), float(y), logical = false)]
  (d.px + float(x - d.x) / d.scale, d.py + float(y - d.y) / d.scale)

proc toPixel*(ds: openArray[Display], x, y: float): tuple[x, y: int32] =
  if ds.len == 0: return (int32(round(x)), int32(round(y)))
  let d = ds[nearest(ds, x, y, logical = true)]
  (d.x + int32(round((x - d.px) * d.scale)), d.y + int32(round((y - d.py) * d.scale)))
