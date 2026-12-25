## macOS Accessibility (AXUIElement) with the same surface as nim-winuia, so the
## element tools behave the same: compact numbered snapshots, diffs and actions.

import std/[json, locks, math, monotimes, options, os, sets, strutils, tables, times, unicode]
import ../../coords
import ./[capture, shim, windows]

type
  ToggleStateKind* = enum tsOff = "Off", tsOn = "On", tsIndeterminate = "Indeterminate"
  ExpandStateKind* = enum
    esCollapsed = "Collapsed", esExpanded = "Expanded",
    esPartiallyExpanded = "PartiallyExpanded", esLeafNode = "LeafNode"

  UiRect* = object
    left*, top*, right*, bottom*: int32
  UiPoint* = object
    x*, y*: int32

  UiElement* = object
    snap*: int64
    index*: int
    scrollable: bool

  SnapshotOptions* = object
    maxDepth*, maxNodes*, maxNameLen*, maxValueLen*: int
    pruneOffscreen*, includeStaticText*, includeEmptyInteractive*, verbose*: bool

  SnapshotNode* = object
    refId*: int
    role*, rawRole*, name*, value*, automationId*, helpText*: string
    isPassword*, isEnabled*, isOffscreen*, hasFocus*: bool
    toggleState*: Option[ToggleStateKind]
    expandState*: Option[ExpandStateKind]
    isSelected*: Option[bool]
    rect*: UiRect
    element*: UiElement

  Snapshot* = object
    snapshotId*: uint64
    rootHwnd*: int64
    rootTitle*: string
    nodes*: seq[SnapshotNode]
    truncated*: bool
    totalVisited*: int
    nativeSnap: int64

  SnapshotStore* = ref object
    lock: Lock
    nextId: uint64
    maxSnapshots: int
    snapshots: seq[Snapshot]

  UiaClient* = ref object

  InvokeResult* = object
    invoked*, elementGone*: bool
  ToggleResult* = object
    previous*, current*: ToggleStateKind
    changed*, elementGone*: bool
  ValueResult* = object
    previous*, current*: string
    redacted*, matches*: bool
  SelectionResult* = object
    wasSelected*, isSelected*, elementGone*: bool
  ExpandResult* = object
    previous*, current*: ExpandStateKind
    changed*: bool
  ScrollInfo* = object
    horizontalPercent*, verticalPercent*: float64
  TextResult* = object
    text*: string
    truncated*: bool

  UiaEvent* = object
    hwnd*: int64
    pid*: int32
    name*, className*: string

  DialogButton* = object
    name*: string
    element: UiElement
  ModalDialogInfo* = object
    hwnd*: int64
    pid*: int32
    title*, className*, messageText*, source*: string
    buttons*: seq[DialogButton]

proc requireAx() =
  if not hasAccessibility():
    discard cu_permission(1, 1)
    raise permissionError("read or press the controls inside apps", "Accessibility")

proc newUiaClient*(): UiaClient =
  requireAx()
  UiaClient()

proc defaultSnapshotOptions*(): SnapshotOptions =
  # Mac apps (and especially Electron ones) nest much deeper than Windows ones.
  SnapshotOptions(maxDepth: 30, maxNodes: 400, maxNameLen: 80, maxValueLen: 120, pruneOffscreen: true)

const Roles = {
  "AXButton": "button", "AXTextField": "edit", "AXTextArea": "edit", "AXSearchField": "edit",
  "AXCheckBox": "checkbox", "AXRadioButton": "radio", "AXPopUpButton": "combobox",
  "AXComboBox": "combobox", "AXMenuButton": "splitbutton", "AXMenu": "menu", "AXMenuBar": "menubar",
  "AXMenuItem": "menuitem", "AXMenuBarItem": "menuitem", "AXLink": "link", "AXRow": "listitem",
  "AXCell": "dataitem", "AXSlider": "slider", "AXIncrementor": "spinner", "AXDisclosureTriangle": "treeitem",
  "AXStaticText": "text", "AXHeading": "text", "AXImage": "image", "AXScrollArea": "pane",
  "AXWebArea": "document", "AXGroup": "group", "AXWindow": "window", "AXTable": "table",
  "AXOutline": "tree", "AXList": "list", "AXTabGroup": "tab", "AXToolbar": "toolbar",
  "AXSheet": "dialog", "AXScrollBar": "scrollbar", "AXSwitch": "checkbox"}.toTable

const Interactive = ["button", "edit", "checkbox", "radio", "combobox", "splitbutton", "menuitem",
  "link", "listitem", "slider", "spinner", "treeitem", "tabitem", "dataitem", "document"]

proc clip(s: string, maxLen: int): string =
  result = s.multiReplace(("\n", " "), ("\r", " "), ("\t", " "), ("\"", "'"))
  if maxLen > 0 and result.runeLen > maxLen:
    result = result.runeSubStr(0, maxLen) & "…"

proc parseNode(n: JsonNode, el: UiElement): SnapshotNode =
  let raw = n["role"].getStr()
  let sub = n["subrole"].getStr()
  var role = Roles.getOrDefault(raw, raw.replace("AX", "").toLowerAscii())
  if sub == "AXTabButton": role = "tabitem"
  elif sub == "AXSwitch" or sub == "AXToggle": role = "checkbox"
  result = SnapshotNode(
    role: role, rawRole: raw, name: n["name"].getStr(), value: n["value"].getStr(),
    automationId: n["id"].getStr(), helpText: n["help"].getStr(),
    isPassword: n["password"].getBool(), isEnabled: n["enabled"].getBool(),
    hasFocus: n["focused"].getBool(), element: el)
  if role == "checkbox":
    result.toggleState = some(case result.value
      of "1": tsOn
      of "0": tsOff
      else: tsIndeterminate)
    result.value = ""
  if n["selected"].kind == JBool and (role in ["radio", "tabitem", "listitem", "menuitem", "dataitem"]):
    result.isSelected = some(n["selected"].getBool())
  if role in ["radio", "tabitem"] and result.value in ["0", "1"]:
    result.isSelected = some(result.value == "1")
    result.value = ""
  if n["expanded"].kind == JBool:
    result.expandState = some(if n["expanded"].getBool(): esExpanded else: esCollapsed)
  let ds = displays()
  let x = n["x"].getFloat()
  let y = n["y"].getFloat()
  let w = n["w"].getFloat()
  let h = n["h"].getFloat()
  if w > 0 and h > 0:
    let a = toPixel(ds, x, y)
    let b = toPixel(ds, x + w - 1, y + h - 1)
    result.rect = UiRect(left: a.x, top: a.y, right: b.x + 1, bottom: b.y + 1)
  result.isOffscreen = w <= 0 or h <= 0

proc snapshotWindow*(c: UiaClient, hwnd: HWND, opts: SnapshotOptions): Snapshot =
  requireAx()
  let win = findWindowByFilter(hwndVal = int64(hwnd))
  if win.isNone:
    raise newException(CatchableError, "Window not found: " & $hwnd)
  let data = takeString(cu_ax_snapshot(cint(win.get().pid), uint32(hwnd), cint(opts.maxDepth),
                                       cint(max(2000, opts.maxNodes * 8))))
  if data.len == 0:
    raise newException(CatchableError, "That app does not expose its controls. Use screenshot and click instead.")
  let j = parseJson(data)
  result = Snapshot(rootHwnd: int64(hwnd), rootTitle: j["title"].getStr(),
                    truncated: j["truncated"].getBool(), nativeSnap: j["snap"].getBiggestInt())
  let wr = win.get().rect
  var i = -1
  for n in j["nodes"]:
    inc i
    inc result.totalVisited
    var node = parseNode(n, UiElement(snap: result.nativeSnap, index: i,
                                      scrollable: n["role"].getStr() == "AXScrollArea"))
    if node.rect.right > node.rect.left:
      node.isOffscreen = node.rect.right <= wr.left or node.rect.left >= wr.right or
                         node.rect.bottom <= wr.top or node.rect.top >= wr.bottom
    if opts.pruneOffscreen and node.isOffscreen: continue
    let keep =
      if node.role in Interactive:
        opts.includeEmptyInteractive or node.name.len > 0 or node.value.len > 0 or
          node.automationId.len > 0 or node.isPassword or node.hasFocus or node.role == "edit"
      elif node.element.scrollable: true
      elif node.role == "text": opts.includeStaticText and (node.name.len > 0 or node.value.len > 0)
      else: false
    if not keep: continue
    if result.nodes.len >= opts.maxNodes:
      result.truncated = true
      break
    node.refId = result.nodes.len + 1
    result.nodes.add(node)
  # An app that draws its own interface (Zed is one) shows little more than a window.
  if result.nodes.len == 0 and result.totalVisited < 10:
    raise newException(CatchableError, "That app does not expose its controls. Use screenshot and click instead.")

proc line(prefix: string, n: SnapshotNode, o: SnapshotOptions): string =
  result = prefix & "[" & $n.refId & "] " & n.role
  let nm = clip(n.name, o.maxNameLen)
  if nm.len > 0: result.add(" \"" & nm & "\"")
  if n.isPassword: result.add(" [password]")
  elif n.value.len > 0 and n.value != n.name: result.add(" val=\"" & clip(n.value, o.maxValueLen) & "\"")
  if n.toggleState.isSome:
    result.add(case n.toggleState.get()
      of tsOn: " [on]"
      of tsOff: " [off]"
      of tsIndeterminate: " [indeterminate]")
  if n.expandState.isSome:
    result.add(if n.expandState.get() == esExpanded: " [expanded]" else: " [collapsed]")
  if n.isSelected == some(true): result.add(" [selected]")
  if n.hasFocus: result.add(" [focus]")
  if not n.isEnabled: result.add(" [disabled]")
  if n.isOffscreen: result.add(" [offscreen]")

proc formatSnapshot*(snap: Snapshot, opts: SnapshotOptions = defaultSnapshotOptions()): string =
  var lines = @["# snapshot=" & $snap.snapshotId & " hwnd=0x" & toHex(uint64(snap.rootHwnd)) &
                " title=\"" & clip(snap.rootTitle, opts.maxNameLen) & "\" nodes=" & $snap.nodes.len &
                " truncated=" & $snap.truncated]
  for n in snap.nodes: lines.add(line("", n, opts))
  lines.join("\n")

proc key(n: SnapshotNode): string = n.rawRole & "|" & n.automationId & "|" & n.name & "|" & $n.rect

proc changed(a, b: SnapshotNode): bool =
  a.value != b.value or a.isEnabled != b.isEnabled or a.hasFocus != b.hasFocus or
    a.toggleState != b.toggleState or a.expandState != b.expandState or a.isSelected != b.isSelected

proc formatSnapshotDiff*(prev, curr: Snapshot, opts: SnapshotOptions = defaultSnapshotOptions()): string =
  var before = initTable[string, SnapshotNode]()
  for n in prev.nodes: before[key(n)] = n
  var seen = initHashSet[string]()
  var added, altered, removed: seq[string]
  for n in curr.nodes:
    let k = key(n)
    seen.incl(k)
    if k notin before: added.add(line("+ ", n, opts))
    elif changed(before[k], n): altered.add(line("~ ", n, opts))
  for n in prev.nodes:
    if key(n) notin seen: removed.add(line("- ", n, opts))
  var lines = @["# diff prev=" & $prev.snapshotId & " snapshot=" & $curr.snapshotId & " hwnd=0x" &
                toHex(uint64(curr.rootHwnd)) & " +" & $added.len & " -" & $removed.len &
                " ~" & $altered.len & " total=" & $curr.nodes.len]
  lines.add(added)
  lines.add(removed)
  lines.add(altered)
  if added.len + altered.len + removed.len == 0: lines.add("(no changes)")
  lines.join("\n")

proc newSnapshotStore*(maxSnapshots: int = 2): SnapshotStore =
  result = SnapshotStore(nextId: 1, maxSnapshots: max(1, maxSnapshots))
  initLock(result.lock)

proc save*(store: SnapshotStore, snap: var Snapshot): uint64 =
  withLock store.lock:
    snap.snapshotId = store.nextId
    inc store.nextId
    store.snapshots.add(snap)
    while store.snapshots.len > store.maxSnapshots:
      cu_ax_release(store.snapshots[0].nativeSnap)
      store.snapshots.delete(0)
    result = snap.snapshotId

proc previousForHwnd*(store: SnapshotStore, hwnd: int64): Option[Snapshot] =
  withLock store.lock:
    for i in countdown(store.snapshots.len - 1, 0):
      if store.snapshots[i].rootHwnd == hwnd: return some(store.snapshots[i])
    return none(Snapshot)

proc resolveRefNode*(store: SnapshotStore, refId: int, snapshotId: uint64 = 0): SnapshotNode =
  withLock store.lock:
    if store.snapshots.len == 0:
      raise newException(CatchableError, "No snapshots available")
    let want = if snapshotId == 0: store.snapshots[^1].snapshotId else: snapshotId
    for s in store.snapshots:
      if s.snapshotId == want:
        if refId < 1 or refId > s.nodes.len:
          raise newException(CatchableError, "Ref not found in snapshot " & $want & ": " & $refId)
        return s.nodes[refId - 1]
    raise newException(CatchableError, "Snapshot not found or evicted: " & $want)

proc resolveRef*(store: SnapshotStore, refId: int, snapshotId: uint64 = 0): UiElement =
  store.resolveRefNode(refId, snapshotId).element

proc close*(store: SnapshotStore) =
  withLock store.lock:
    for s in store.snapshots: cu_ax_release(s.nativeSnap)
    store.snapshots.setLen(0)

# -- actions -----------------------------------------------------------------

proc live(el: UiElement): Option[SnapshotNode] =
  requireAx()
  let data = takeString(cu_ax_info(el.snap, cint(el.index)))
  if data.len == 0: return none(SnapshotNode)
  let j = parseJson(data)
  if j.hasKey("gone"): none(SnapshotNode) else: some(parseNode(j, el))

proc need(el: UiElement): SnapshotNode =
  let n = el.live()
  if n.isNone:
    raise newException(CatchableError, "That control is gone. Take a new uia_snapshot.")
  n.get()

proc perform(el: UiElement, action: string): bool =
  cu_ax_perform(el.snap, cint(el.index), cstring(action)) != 0

proc resolveClickPoint*(el: UiElement, fallback: UiRect = UiRect()): Option[UiPoint] =
  let n = el.live()
  let r = if n.isSome and n.get().rect.right > n.get().rect.left: n.get().rect else: fallback
  if r.right <= r.left or r.bottom <= r.top: return none(UiPoint)
  some(UiPoint(x: (r.left + r.right) div 2, y: (r.top + r.bottom) div 2))

proc invoke*(el: UiElement): InvokeResult =
  discard el.need()
  if not (el.perform("AXPress") or el.perform("AXConfirm") or el.perform("AXShowMenu")):
    raise newException(CatchableError, "This control can't be pressed directly. Use uia_click_ref.")
  sleep(30)
  InvokeResult(invoked: true, elementGone: el.live().isNone)

proc toggle*(el: UiElement): ToggleResult =
  let before = el.need()
  if before.toggleState.isNone:
    raise newException(CatchableError, "That control is not a checkbox or switch.")
  if not el.perform("AXPress"):
    raise newException(CatchableError, "Could not toggle. Use uia_click_ref.")
  sleep(60)
  let after = el.live()
  result.previous = before.toggleState.get()
  result.current = if after.isSome and after.get().toggleState.isSome: after.get().toggleState.get() else: result.previous
  result.changed = result.current != result.previous
  result.elementGone = after.isNone

proc setToggle*(el: UiElement, target: ToggleStateKind): ToggleResult =
  let now = el.need()
  if now.toggleState == some(target):
    return ToggleResult(previous: target, current: target)
  el.toggle()

proc setValue*(el: UiElement, value: string): ValueResult =
  let before = el.need()
  discard cu_ax_set_bool(el.snap, cint(el.index), "AXFocused", 1)
  if cu_ax_set_string(el.snap, cint(el.index), "AXValue", cstring(value)) == 0:
    raise newException(CatchableError, "This field does not accept a value directly. Click it and use type_text.")
  sleep(30)
  let after = el.live()
  let now = if after.isSome: after.get().value else: ""
  if before.isPassword:
    ValueResult(redacted: true, matches: true, previous: "[redacted]", current: "[redacted]")
  else:
    ValueResult(previous: before.value, current: now, matches: now == value)

proc selectItem*(el: UiElement): SelectionResult =
  let before = el.need()
  # macOS often accepts "AXSelected" and ignores it (radio buttons do), so look, then press.
  let accepted = before.role != "radio" and cu_ax_set_bool(el.snap, cint(el.index), "AXSelected", 1) != 0
  if accepted: sleep(60)
  var after = el.live()
  if not accepted or (after.isSome and after.get().isSelected != some(true)):
    if not el.perform("AXPress") and not accepted:
      raise newException(CatchableError, "Could not select that item. Use uia_click_ref.")
    sleep(60)
    after = el.live()
  SelectionResult(wasSelected: before.isSelected == some(true),
                  isSelected: after.isSome and after.get().isSelected == some(true),
                  elementGone: after.isNone)

proc setExpanded(el: UiElement, want: bool): ExpandResult =
  let before = el.need()
  result.previous = before.expandState.get(esLeafNode)
  if before.expandState != some(if want: esExpanded else: esCollapsed):
    # A pop-up button accepts "AXExpanded" without opening, so its menu is pressed open.
    let menu = before.role in ["combobox", "splitbutton"]
    if menu or cu_ax_set_bool(el.snap, cint(el.index), "AXExpanded", cint(ord(want))) == 0:
      if not el.perform(if want: "AXShowMenu" else: "AXCancel") and not el.perform("AXPress"):
        raise newException(CatchableError, "This control can't be expanded or collapsed. Use uia_click_ref.")
    sleep(150)
  let after = el.live()
  result.current = if after.isSome: after.get().expandState.get(if want: esExpanded else: esCollapsed) else: result.previous
  result.changed = result.current != result.previous

proc expand*(el: UiElement): ExpandResult = el.setExpanded(true)
proc collapse*(el: UiElement): ExpandResult = el.setExpanded(false)

proc scrollIntoView*(el: UiElement) =
  discard el.need()
  if not el.perform("AXScrollToVisible"):
    raise newException(CatchableError, "This control can't scroll itself into view. Use the scroll tool.")

proc setScrollPercent*(el: UiElement, h, v: Option[float64]): ScrollInfo =
  discard el.need()
  let vv = cu_ax_scroll(el.snap, cint(el.index), 0, if v.isSome: clamp(v.get() / 100.0, 0.0, 1.0) else: -1.0)
  let hv = cu_ax_scroll(el.snap, cint(el.index), 1, if h.isSome: clamp(h.get() / 100.0, 0.0, 1.0) else: -1.0)
  if vv < 0 and hv < 0:
    raise newException(CatchableError, "That control has no scroll bar. Use the scroll tool.")
  ScrollInfo(horizontalPercent: max(0.0, hv) * 100, verticalPercent: max(0.0, vv) * 100)

proc readText*(el: UiElement, maxChars: int = 8192): TextResult =
  let n = el.need()
  if n.isPassword:
    raise newException(CatchableError, "I won't read password fields.")
  let text = if n.value.len > 0: n.value else: n.name
  if text.runeLen > maxChars:
    TextResult(text: text.runeSubStr(0, maxChars), truncated: true)
  else:
    TextResult(text: text)

proc waitForWindowOpened*(c: UiaClient, title, className: string, pid: int32, timeoutMs: int): Option[UiaEvent] =
  var known = initHashSet[int64]()
  for w in listVisibleWindows(): known.incl(w.hwnd)
  let deadline = getMonoTime() + initDuration(milliseconds = max(0, timeoutMs))
  while getMonoTime() < deadline:
    sleep(80)
    for w in listVisibleWindows(title):
      if w.hwnd in known: continue
      if className.len > 0 and w.className != className: continue
      if pid != 0 and w.pid != pid: continue
      return some(UiaEvent(hwnd: w.hwnd, pid: w.pid, name: w.title, className: w.className))
  none(UiaEvent)

proc detectModals*(c: UiaClient, hwnd: HWND, pid: int32): seq[ModalDialogInfo] =
  ## Sheets and dialogs attached to the window.
  var opts = defaultSnapshotOptions()
  opts.maxDepth = 6
  requireAx()
  let win = findWindowByFilter(hwndVal = int64(hwnd))
  if win.isNone: return
  let data = takeString(cu_ax_snapshot(cint(win.get().pid), uint32(hwnd), 6, 600))
  if data.len == 0: return
  let j = parseJson(data)
  let snap = j["snap"].getBiggestInt()
  var current = -1
  var depth = 0
  var i = -1
  for n in j["nodes"]:
    inc i
    let role = n["role"].getStr()
    let sub = n["subrole"].getStr()
    let d = n["depth"].getInt()
    if role == "AXSheet" or sub in ["AXDialog", "AXSystemDialog"]:
      result.add(ModalDialogInfo(hwnd: int64(hwnd), pid: win.get().pid, title: n["name"].getStr(),
                                 className: role, source: "window_modal"))
      current = result.high
      depth = d
    elif current >= 0 and d > depth:
      if role == "AXButton" and n["name"].getStr().len > 0:
        result[current].buttons.add(DialogButton(name: n["name"].getStr(), element: UiElement(snap: snap, index: i)))
      elif role == "AXStaticText":
        let text = if n["value"].getStr().len > 0: n["value"].getStr() else: n["name"].getStr()
        if text.len > 0:
          result[current].messageText.add((if result[current].messageText.len > 0: " " else: "") & text)
    elif current >= 0 and d <= depth:
      current = -1
  if result.len == 0: cu_ax_release(snap)

proc dismissModalButton*(m: ModalDialogInfo, button: string): InvokeResult =
  let want = button.strip().toLowerAscii()
  for b in m.buttons:
    if b.name.toLowerAscii() == want:
      return b.element.invoke()
  var names: seq[string]
  for b in m.buttons: names.add(b.name)
  raise newException(CatchableError, "No button called '" & button & "'. Buttons: " & names.join(", "))
