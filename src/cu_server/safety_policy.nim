## Who may clear or weaken the emergency stop. Pure logic, shared by every platform.

import std/strutils

const HumanOnlyActions* = ["failsafe_trip", "failsafe_reset"]

proc agentMayReset*(tripReason: string, allowAgentReset: bool): bool =
  ## A stop raised by a person (shake, hotkey, corner) is only cleared by a
  ## person, unless the operator opted in with --allow-agent-reset.
  allowAgentReset or tripReason in ["none", "manual"]

proc resetRefusedMessage*(resetHotkey: string): string =
  "A person stopped me, so I can't restart myself. Press " & resetHotkey &
  " on the keyboard when you want me to continue, or start the server with --allow-agent-reset."

proc hotkeyChangeRefusal*(actions: openArray[string], changesShake, allowAgentReset: bool): string =
  ## Returns "" when the change is allowed, otherwise the reason to show.
  if allowAgentReset:
    return ""
  if changesShake:
    return "Only a person can change the mouse-shake stop. Restart the server with different --shake-* settings."
  for a in actions:
    if a.strip().toLowerAscii() in HumanOnlyActions:
      return "Only a person can change the emergency stop hotkeys. Restart the server with --failsafe-hotkey or --hotkey."
  ""
