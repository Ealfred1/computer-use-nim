import std/[os, strutils, unittest]
import ../src/cu_server/[safety_policy, hotkeys]

const ReadOnlyTools = ["office_list_sessions", "excel_read_range", "word_read_text"]

suite "emergency stop rules":
  test "only a person clears a stop raised by a person":
    for reason in ["hotkey", "mouse_shake", "corner"]:
      check not agentMayReset(reason, allowAgentReset = false)
      check agentMayReset(reason, allowAgentReset = true)
    check agentMayReset("manual", false)

  test "agent cannot weaken the stop":
    check hotkeyChangeRefusal(["failsafe_trip"], false, false).len > 0
    check hotkeyChangeRefusal(["Failsafe_Reset"], false, false).len > 0
    check hotkeyChangeRefusal([], true, false).len > 0
    check hotkeyChangeRefusal(["voice_ptt"], false, false) == ""
    check hotkeyChangeRefusal(["failsafe_trip"], true, true) == ""

  test "a reset hotkey exists by default":
    let b = defaultHotkeyBindings()
    check findBinding(b, "failsafe_reset") >= 0
    check b[findBinding(b, "failsafe_reset")].enabled

  test "every changing Office tool checks the stop":
    let src = readFile(currentSourcePath().parentDir / ".." / "src" / "cu_server" / "tools_office.nim")
    let blocks = src.split("mcp.registerTool(")
    check blocks.len - 1 == 37
    for i in 1 ..< blocks.len:
      let name = blocks[i].split('"')[1]
      if name notin ReadOnlyTools:
        checkpoint name
        check "checkAndGuard" in blocks[i]
