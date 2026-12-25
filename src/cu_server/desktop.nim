## The one place that picks the code for this operating system. Tools import
## this and nothing system specific.

when defined(windows):
  import winim/lean
  import winim/inc/uiautomation
  import nim_wincap/[dpi, capture]
  import nim_winuia/[client as uiaclient, com as uiacom, types as uiatypes,
                     patterns as uiapat, snapshot as uiasnap, events as uiaev, modal as uiamodal]
  import ./[failsafe, input, pen_input, windows]
  export dpi, capture, uiaclient, uiatypes, uiapat, uiasnap, uiaev, uiamodal,
         failsafe, input, pen_input, windows
  export lean.HWND

  type UiElement* = uiacom.ComPtr[IUIAutomationElement]

  proc activeWindowId*(): int64 {.gcsafe.} = cast[int64](GetForegroundWindow())
else:
  import ./platform/unix/[capture, failsafe, input, uia, windows]
  export capture, failsafe, input, uia, windows
