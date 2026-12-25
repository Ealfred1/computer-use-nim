import std/unittest
import ../src/cu_server/coords

proc disp(x, y, w, h, s: float, primary = false): Display =
  Display(px: x, py: y, pw: w, ph: h, scale: s, isPrimary: primary)

suite "desktop pixel coordinates":
  test "one Retina screen":
    var d = @[disp(0, 0, 1512, 982, 2, true)]
    layoutDisplays(d)
    check d[0].w == 3024 and d[0].h == 1964
    check toLogical(d, 3000, 100) == (1500.0, 50.0)
    check toPixel(d, 1500, 50) == (3000'i32, 100'i32)

  test "mixed scales never overlap and round-trip":
    var d = @[disp(0, 0, 1512, 982, 2, true), disp(1512, 0, 2560, 1080, 1),
              disp(-1920, 100, 1920, 1080, 1), disp(0, -1080, 1920, 1080, 1)]
    layoutDisplays(d)
    check d[1].x == 3024
    check d[2].x == -1920 and d[2].y == 200
    check d[3].y == -1080
    for i in 0 ..< d.len:
      for j in i + 1 ..< d.len:
        check d[i].x + d[i].w <= d[j].x or d[j].x + d[j].w <= d[i].x or
              d[i].y + d[i].h <= d[j].y or d[j].y + d[j].h <= d[i].y
      for (ox, oy) in [(0'i32, 0'i32), (10'i32, 20'i32), (d[i].w - 1, d[i].h - 1)]:
        let p = toLogical(d, d[i].x + ox, d[i].y + oy)
        check toPixel(d, p.x, p.y) == (d[i].x + ox, d[i].y + oy)
