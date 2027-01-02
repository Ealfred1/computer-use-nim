## Browser tabs on macOS, read and switched through the browser's own scripting support.
## Reading the screen only finds the tabs that are drawn; this finds all of them.
## The first use of each browser makes macOS ask the person to allow it.

import std/[json, options, strutils]
import nim_mcp/[types as mcptypes, server]
import ./[arg_check, audit, desktop, state]
import ./platform/unix/shim

const Script = staticRead("browser_tabs.js")

const Browsers = ["company.thebrowser.dia", "com.google.Chrome", "com.apple.Safari",
                  "com.brave.Browser", "com.microsoft.edgemac"]

proc frontBrowser(): string {.gcsafe.} =
  let front = getActiveWindowSummary()
  if front.isSome and front.get().className in Browsers: front.get().className else: ""

proc runScript(args: openArray[string]): JsonNode {.gcsafe.} =
  let res = parseJson(takeString(cu_osascript(cstring(Script), cstring(args.join("\x1f")), 90)))
  let err = res["err"].getStr()
  if res["status"].getInt() != 0:
    if "-1743" in err:
      return %*{"error": "macOS has not allowed Computer Use to control that browser. The person can " &
        "allow it in System Settings, Privacy & Security, Automation."}
    if res["timedOut"].getBool():
      return %*{"error": "No answer from the browser. macOS may be asking the person to allow " &
        "Computer Use to control it: ask them to answer that prompt, then try again."}
    return %*{"error": "The browser refused: " & err.strip()}
  parseJson(res["out"].getStr())

proc registerBrowserTools*(mcp: McpServer, st: AppState) =
  proc reply(ctx: McpRequestContext, name: string, call: openArray[string], args: JsonNode): McpToolResult {.gcsafe.} =
    let blocked = checkPrivacyBlock(st.cfg.privateApps)
    if blocked.len > 0:
      return errorResult("Blocked by privacy rule while '" & blocked & "' is foreground.")
    var res: JsonNode
    {.gcsafe.}:
      res = runScript(call)
    if res.hasKey("error"): return errorResult(res["error"].getStr())
    st.audit.record(ctx.clientLabel, name, "ok", 0, args)
    okText($res)

  mcp.addTool(
    "browser_tabs",
    "Every open tab of a browser (Dia, Chrome, Safari, Brave, Edge), including tabs not shown on screen " &
    "and windows on other desktops: id, title, address, and which is active. Look here before opening a " &
    "new window or tab. Use filter to search a long list.",
    %*{"type": "object", "properties": {
      "app": {"type": "string", "description": "Browser name. Default: the front browser, else one that is running."},
      "filter": {"type": "string", "description": "Only tabs whose title or address contains this."},
      "limit": {"type": "integer", "minimum": 1, "maximum": 1000}}},
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      let app = args.getOrDefault("app").getStr()
      reply(ctx, "browser_tabs", ["list", (if app.len > 0: app else: frontBrowser()),
        args.getOrDefault("filter").getStr(), $args.getOrDefault("limit").getInt(100)], args),
    annotations = some(McpToolAnnotations(readOnlyHint: some(true))),
    requiredScopes = ["read"]
  )

  mcp.addTool(
    "browser_tab_focus",
    "Switch to a tab listed by browser_tabs, bringing its window forward.",
    %*{"type": "object", "required": ["app", "id"],
       "properties": {"app": {"type": "string"}, "id": {"type": "string"}}},
    proc(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
      st.failsafe.checkAndGuard()
      reply(ctx, "browser_tab_focus", ["focus", args["app"].getStr(), args["id"].getStr()], args),
    requiredScopes = ["input"]
  )
