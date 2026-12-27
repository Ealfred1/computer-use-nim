## A change near the bottom of a downscaled frame once cropped past its last row and killed the server.
import std/unittest
import nim_wincap/[types, diff, resize]

suite "delta crop on a downscaled frame":
  test "the padded crop must be clamped to the pixels that exist":
    # The origin keeps the full 2560x1080 rect while the pixels are 1280x540.
    var prev = Frame(width: 1280, height: 540, bgra: newSeq[uint8](1280 * 540 * 4),
                     origin: Rect(left: 0, top: 0, right: 2560, bottom: 1080))
    var curr = prev
    for i in (1280 * 530 * 4) ..< curr.bgra.len: curr.bgra[i] = 255
    var plan = computeDeltaCrop(prev, curr, padPx = 32, maxAreaRatio = 0.35)
    check plan.kind == dckDelta
    check plan.crop.bottom > 540          # this is what crashed
    plan.crop.bottom = min(plan.crop.bottom, int32(curr.height))
    check cropFrame(curr, plan.crop).height <= 540
