## Checks a tool call's arguments against the tool's declared types before it runs.
## Release builds use --panics:on, where iterating a string as an array, or an
## out-of-range conversion, ends the whole process. A bad request gets an error instead.

import std/[json, math, options]
import nim_mcp/[types as mcptypes, server]

const Limit = 2_147_483_647.0

proc problem(schema, value: JsonNode, name: string): string =
  if schema == nil or schema.kind != JObject or not schema.hasKey("type") or schema["type"].kind != JString:
    return ""
  let wanted = schema["type"].getStr()
  let fits = case wanted
    of "object": value.kind == JObject
    of "array": value.kind == JArray
    of "string": value.kind == JString
    of "boolean": value.kind == JBool
    of "integer": value.kind == JInt or (value.kind == JFloat and value.getFloat() == trunc(value.getFloat()))
    of "number": value.kind in {JInt, JFloat}
    else: true
  if not fits: return "'" & name & "' must be " & (if wanted in ["object", "array", "integer"]: "an " else: "a ") & wanted & "."
  case value.kind
  of JInt, JFloat:
    # Window ids are 64-bit (GNOME's pass 2^31) and are never narrowed.
    if name == "hwnd": return ""
    let n = value.getFloat()
    if not (n >= -Limit - 1 and n <= Limit): return "'" & name & "' is out of range."
  of JArray:
    if schema.hasKey("items"):
      for i, item in value.elems:
        let found = problem(schema["items"], item, name & "[" & $i & "]")
        if found.len > 0: return found
  of JObject:
    if schema.hasKey("properties"):
      for key, sub in schema["properties"]:
        if value.hasKey(key):
          let found = problem(sub, value[key], name & "." & key)
          if found.len > 0: return found
  else: discard

proc checkArgs*(schema, args: JsonNode): string =
  ## "" when the arguments are usable. Nulls are dropped (the same as leaving the
  ## argument out) and whole-number floats become integers where one is declared.
  if schema == nil or args == nil or args.kind != JObject or not schema.hasKey("properties"): return ""
  var absent: seq[string]
  for key, value in args:
    if value.kind == JNull: absent.add(key)
  for key in absent: args.delete(key)
  if schema.hasKey("required"):
    for key in schema["required"]:
      if not args.hasKey(key.getStr()): return "'" & key.getStr() & "' is required."
  for key, sub in schema["properties"]:
    if not args.hasKey(key): continue
    let found = problem(sub, args[key], key)
    if found.len > 0: return found
    if args[key].kind == JFloat and sub.hasKey("type") and sub["type"] == %"integer":
      args[key] = %int(args[key].getFloat())

proc addTool*(mcp: McpServer, name, description: string, inputSchema: JsonNode, handler: McpToolHandler,
              annotations: Option[McpToolAnnotations] = none(McpToolAnnotations),
              requiredScopes: openArray[string] = []) =
  ## `registerTool`, with the arguments checked first.
  mcp.registerTool(name, description, inputSchema,
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      var bad = ""
      {.gcsafe.}:
        bad = checkArgs(inputSchema, args)
      if bad.len > 0: return errorResult(bad)
      handler(ctx, args),
    annotations = annotations,
    requiredScopes = requiredScopes)
