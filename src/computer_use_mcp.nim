## Single-binary entrypoint for computer_use_mcp (Nim 2.4+).

import std/[os, sets, strutils]
import nim_mcp/[types as mcptypes, security, server, stdio, http]
import ./cu_server/[config, state, system_actions,
                    tools_screen, tools_window, tools_uia, tools_system]
when defined(macosx):
  import cu_server/tools_browser
when not defined(noOffice):
  import ./cu_server/tools_office
elif not defined(windows):
  import ./cu_server/tools_office_files

const
  CoreTools = toHashSet([
    "get_screen_state", "screenshot", "loupe_at", "wait_for_screen_change", "find_color",
    "click", "move", "drag", "scroll", "type_text", "click_and_type", "press_key",
    "run_actions", "wait", "get_active_window", "list_windows", "focus_window",
    "move_window", "launch_app", "wait_for_window", "window_control", "set_target_window",
    "clipboard_get", "clipboard_set", "get_status", "reset_failsafe", "get_hotkeys", "set_hotkeys",
    "uia_snapshot", "uia_click_ref", "uia_invoke", "uia_toggle", "uia_set_value",
    "menu_list", "menu_select", "uia_select", "uia_expand", "uia_scroll", "uia_read_text", "uia_detect_modals", "uia_dismiss_modal",
    "cancel_pending_power_action", "request_system_action", "confirm_system_action"
  ])
  CreativeExtras = toHashSet([
    "draw_path", "extract_contours", "sample_pixels", "get_cursor_pos", "list_monitors"
  ])

var gPowerMgr: PowerManager = nil

proc onFailsafeTrip() {.gcsafe, raises: [].} =
  {.gcsafe.}:
    if gPowerMgr != nil:
      gPowerMgr.cancelPendingSafe()

proc makeProfileFilter(profile: string): ToolFilterFn =
  let p = profile.toLowerAscii()
  if p == "all" or p.len == 0:
    return nil
  return proc(def: McpToolDef, scopes: HashSet[string]): bool {.gcsafe.} =
    let n = def.name
    case p
    of "core": n in CoreTools
    of "desktop":
      not (n.startsWith("excel_") or n.startsWith("word_") or n.startsWith("ppt_") or n.startsWith("office_"))
    of "office":
      (n in CoreTools) or n.startsWith("excel_") or n.startsWith("word_") or n.startsWith("ppt_") or n.startsWith("office_")
    of "creative":
      (n in CoreTools) or (n in CreativeExtras)
    else: true

const
  CommonAdvice = " Prefer get_screen_state, element refs (uia_snapshot/uia_click_ref/uia_invoke), wait_for_screen_change, find_color, loupe_at and run_actions batches before repeated screenshots. Shaking the mouse hard, or ctrl+alt+shift+esc, stops the agent; only the person can clear that stop."
  serverInstructions =
    when defined(windows): "Windows desktop automation MCP server. Office tools drive the live apps." & CommonAdvice
    elif defined(macosx): "macOS desktop automation MCP server. Use cmd (not ctrl) for app shortcuts. Reuse what is open: check list_windows and browser_tabs before opening a new window or tab. Office tools work on .xlsx/.docx/.pptx files." & CommonAdvice
    else: "Linux (X11) desktop automation MCP server. Office tools work on .xlsx/.docx/.pptx files." & CommonAdvice

proc buildMcpServer*(st: AppState, pm: PowerManager): McpServer =
  result = newMcpServer(
    name = "computer-use-mcp",
    version = "0.2.0",
    instructions = serverInstructions,
    filterToolsByScopes = true
  )
  let filt = makeProfileFilter(st.cfg.toolProfile)
  if filt != nil:
    result.setToolFilter(filt)
  registerScreenTools(result, st)
  registerWindowTools(result, st, pm)
  when defined(macosx):
    registerBrowserTools(result, st)
  registerUiaTools(result, st)
  when not defined(noOffice):
    registerOfficeTools(result, st)
  elif not defined(windows):
    registerFileOfficeTools(result, st)
  registerSystemTools(result, st, pm)

proc main() =
  let cfg =
    try:
      parseCliArgs(commandLineParams())
    except ValueError as e:
      stderr.writeLine("[computer-use-mcp] Error: " & e.msg)
      stderr.writeLine(usageText())
      quit(2)

  if cfg.showHelp:
    stderr.write(usageText())
    stderr.flushFile()
    quit(0)

  if cfg.generatedToken.len > 0:
    stderr.writeLine("[computer-use-mcp] Generated Bearer token: " & cfg.generatedToken)
    stderr.flushFile()

  let pm = newPowerManager(defaultGraceMs = cfg.powerGraceMs, showPopup = not cfg.noApprovalPopup)
  gPowerMgr = pm
  let st = newAppState(cfg, startHotkey = true, onTrip = onFailsafeTrip)
  defer:
    pm.close()
    st.close()

  let mcp = buildMcpServer(st, pm)

  case cfg.transport
  of tmStdio:
    stderr.writeLine("[computer-use-mcp] Ready on stdio (profile=" & cfg.toolProfile &
                     ", shot_mode=" & cfg.defaultShotMode &
                     ", format=" & cfg.defaultFormat &
                     ", hooks=" & $(not cfg.noHooks) &
                     ", mouse_shake=" & $cfg.shakeConfig.enabled & ")")
    stderr.flushFile()
    let tr = newStdioTransport()
    tr.serve(mcp)
  of tmHttp:
    let sec = newDefaultSecurityConfig(
      requireAuth = cfg.requireAuth,
      allowedHosts = cfg.allowedHosts,
      tokens = cfg.tokens,
      allowedIps = cfg.allowedIps
    )
    let httpCfg = newHttpConfig(
      host = cfg.host,
      port = cfg.port,
      path = cfg.path,
      security = sec,
      allowInsecureNoAuth = cfg.allowInsecureNoAuth,
      maxBodyBytes = cfg.maxBodyBytes,
      enableGzip = cfg.enableGzip
    )
    let tr = newHttpTransport(mcp, httpCfg)
    tr.start()

when isMainModule:
  main()
