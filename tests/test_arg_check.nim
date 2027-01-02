import std/[json, unittest]
import ../src/cu_server/arg_check

let schema = %*{"type": "object", "required": ["path"], "properties": {
  "path": {"type": "array", "items": {"type": "string"}},
  "x": {"type": "integer"}, "values": {"type": "array", "items": {"type": "array"}},
  "hwnd": {"type": "integer"}, "anything": {"description": "no type"}}}

suite "tool arguments":
  test "a string where an array is wanted is refused":
    check checkArgs(schema, %*{"path": "Window > Spotify"}) == "'path' must be an array."
  test "wrong items, missing and out of range are refused":
    check checkArgs(schema, %*{"path": ["a", 1]}) == "'path[1]' must be a string."
    check checkArgs(schema, %*{}) == "'path' is required."
    check checkArgs(schema, %*{"path": [], "x": 1e12}) == "'x' is out of range."
    check checkArgs(schema, %*{"path": [], "values": [1]}) == "'values[0]' must be an array."
  test "good arguments pass, nulls are dropped, whole floats become integers":
    let args = %*{"path": ["a"], "x": 5.0, "values": nil, "anything": 3}
    check checkArgs(schema, args) == ""
    check args["x"].kind == JInt and not args.hasKey("values")
  test "window ids may be larger than 32 bits":
    check checkArgs(schema, %*{"path": [], "hwnd": 5_000_000_000}) == ""
