## The Office tools for macOS and Linux, working directly on .xlsx, .docx and
## .pptx files. Same names and arguments as the Windows (live app) tools.

import std/[json, locks, options, os, strutils, tables]
import nim_mcp/[types as mcptypes, server]
import ./[arg_check, audit, desktop, ooxml, state]

type
  FileSession = ref object
    app: string
    books: seq[Package]
  Store = ref object
    lock: Lock
    next: int
    sessions: Table[string, FileSession]

proc checkedPath(st: AppState, path: string, ext: string): string =
  let p = path.strip()
  if p.len == 0:
    raise newException(ValueError, "A file path is required.")
  if not st.cfg.allowUncPaths and (p.startsWith("\\\\") or p.startsWith("//")):
    raise newException(ValueError, "Network share paths are blocked by security policy.")
  result = normalizedPath(absolutePath(expandTilde(p)))
  if not result.toLowerAscii().endsWith(ext):
    raise newException(ValueError, "The path must end in " & ext)
  if st.cfg.allowedPaths.len > 0:
    # Compare real locations so a link inside an allowed folder can't point out of it.
    var real = result
    if fileExists(result): real = expandFilename(result)
    elif dirExists(parentDir(result)): real = expandFilename(parentDir(result)) / extractFilename(result)
    for root in st.cfg.allowedPaths:
      if root.strip().len == 0: continue
      var r = normalizedPath(absolutePath(expandTilde(root.strip())))
      if dirExists(r): r = expandFilename(r)
      if real == r or real.startsWith(r & "/"): return
    raise newException(ValueError, "That path is outside the folders this server is allowed to use.")

proc strArg(args: JsonNode, key: string, default = ""): string =
  if args.hasKey(key) and args[key].kind == JString: args[key].getStr() else: default

proc flag(args: JsonNode, key: string, default = false): bool =
  if args.hasKey(key) and args[key].kind == JBool: args[key].getBool() else: default

proc toCell(n: JsonNode): Cell =
  case n.kind
  of JNull: Cell(kind: ckEmpty)
  of JBool: Cell(kind: ckBool, b: n.getBool())
  of JInt: Cell(kind: ckNumber, n: float(n.getBiggestInt()))
  of JFloat: Cell(kind: ckNumber, n: n.getFloat())
  of JString:
    let s = n.getStr()
    if s.len > 1 and s[0] == '=': Cell(kind: ckFormula, s: s) else: Cell(kind: ckString, s: s)
  else: Cell(kind: ckString, s: $n)

proc toJson(c: Cell): JsonNode =
  case c.kind
  of ckEmpty: newJNull()
  of ckBool: %c.b
  of ckNumber:
    if c.n == float(int64(c.n)) and abs(c.n) < 1e15: %int64(c.n) else: %c.n
  of ckString, ckFormula: %c.s
  of ckError: %("#ERR(" & c.s & ")")

proc session(store: Store, args: JsonNode, app: string): FileSession =
  let id = args.strArg("session")
  if id notin store.sessions or store.sessions[id].app != app:
    raise newException(ValueError, "Unknown " & app & " session: " & id)
  store.sessions[id]

proc book(store: Store, args: JsonNode, app, key: string): Package =
  let s = store.session(args, app)
  let i = if args.hasKey(key): args[key].getInt() else: 0
  if i < 1 or i > s.books.len:
    raise newException(ValueError, "Unknown " & key & " " & $i & " in this session.")
  s.books[i - 1]

type Handler = proc(store: Store, st: AppState, args: JsonNode): JsonNode {.gcsafe.}

proc register(mcp: McpServer, st: AppState, store: Store, name, description: string,
              required: openArray[(string, string)], optional: openArray[(string, string)],
              handler: Handler, readOnly = false) =
  var props = newJObject()
  var req = newJArray()
  for (k, t) in required:
    props[k] = %*{"type": t}
    req.add(%k)
  for (k, t) in optional: props[k] = %*{"type": t}
  for k in ["values", "rows"]:  # tables: every row is itself a list
    if props.hasKey(k): props[k]["items"] = %*{"type": "array"}
  let schema = %*{"type": "object", "properties": props, "required": req}
  proc run(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
    if not readOnly: st.failsafe.checkStopped()
    var payload: JsonNode
    {.gcsafe.}:
      withLock store.lock:
        payload = handler(store, st, args)
    if not readOnly: st.audit.record(ctx.clientLabel, name, "ok", 0, args)
    okText($payload)
  mcp.addTool(name, description, schema, run,
    annotations = (if readOnly: some(McpToolAnnotations(readOnlyHint: some(true))) else: none(McpToolAnnotations)),
    requiredScopes = [if readOnly: "read" else: "office"])

proc open(store: Store, app: string): JsonNode =
  let id = app & "_" & $store.next
  inc store.next
  store.sessions[id] = FileSession(app: app)
  %*{"session": id, "pid": 0, "owned": true, "mode": "files"}

proc add(s: FileSession, p: Package): int =
  s.books.add(p)
  s.books.len

proc saveTo(st: AppState, p: Package, args: JsonNode, ext: string): JsonNode =
  var target = args.strArg("path")
  if target.len > 0:
    target = checkedPath(st, target, ext)
  else:
    if p.path.len == 0: raise newException(ValueError, "This is a new file: pass a path to save it.")
    if p.readOnly: raise newException(ValueError, "It was opened read-only. Pass a different path.")
    target = p.path
  p.save(target)
  p.path = target
  p.readOnly = false
  %*{"ok": true, "path": target}

proc unsupported(mcp: McpServer, name, what: string) =
  proc run(ctx: McpRequestContext, args: JsonNode): McpToolResult {.gcsafe.} =
    errorResult(what & " needs the Office app, and on this system I work on the files directly, so I can't do it.")
  mcp.addTool(name, what & " (Windows only).", %*{"type": "object", "properties": {}}, run,
                   requiredScopes = ["office"])

proc registerFileOfficeTools*(mcp: McpServer, st: AppState) =
  let store = Store(next: 1)
  initLock(store.lock)
  template make(name, desc: string, required, optional: untyped, ro: bool, body: untyped) =
    register(mcp, st, store, name, desc, required, optional,
             proc(store {.inject.}: Store, st {.inject.}: AppState, args {.inject.}: JsonNode): JsonNode {.gcsafe.} = body,
             readOnly = ro)
  template tool(name, desc: string, required, optional: untyped, body: untyped) =
    make(name, desc, required, optional, false, body)
  template readTool(name, desc: string, required, optional: untyped, body: untyped) =
    make(name, desc, required, optional, true, body)
  const noArgs: array[0, (string, string)] = []

  readTool("office_list_sessions", "List open file sessions.", noArgs, noArgs):
    var arr = newJArray()
    for k, v in store.sessions: arr.add(%*{"session": k, "app": v.app, "pid": 0, "owned": true})
    %*{"sessions": arr}

  proc openClose(app, label: string) =
    tool(app & "_open", "Start a " & label & " file session. Works on files; no Office app is needed.",
         noArgs, [("mode", "string"), ("visible", "boolean")]):
      store.open(app)
    tool(app & "_close", "Close the session. Unsaved changes are discarded.", [("session", "string")], noArgs):
      discard store.session(args, app)
      store.sessions.del(args.strArg("session"))
      %*{"closed": true, "session": args.strArg("session")}
  openClose("excel", "spreadsheet")
  openClose("word", "document")
  openClose("ppt", "presentation")

  # -- spreadsheets
  proc sheetList(p: Package): JsonNode =
    result = newJArray()
    for s in p.sheets(): result.add(%s.name)

  tool("excel_create_workbook", "Create a new workbook.", [("session", "string")], noArgs):
    let s = store.session(args, "excel")
    let p = newWorkbook()
    %*{"workbook": s.add(p), "sheets": sheetList(p)}

  tool("excel_open_workbook", "Open an existing .xlsx file.", [("session", "string"), ("path", "string")],
       [("read_only", "boolean")]):
    let s = store.session(args, "excel")
    let p = loadPackage(checkedPath(st, args.strArg("path"), ".xlsx"), args.flag("read_only"))
    %*{"workbook": s.add(p), "sheets": sheetList(p)}

  tool("excel_write_range", "Write a 2D array of values starting at a cell.",
       [("session", "string"), ("workbook", "integer"), ("sheet", "string"), ("start_cell", "string"), ("values", "array")], noArgs):
    var grid: seq[seq[Cell]]
    for row in args["values"]:
      var r: seq[Cell]
      for c in row: r.add(toCell(c))
      grid.add(r)
    store.book(args, "excel", "workbook").writeCells(args.strArg("sheet"), args.strArg("start_cell"), grid)
    %*{"ok": true, "rows": grid.len}

  readTool("excel_read_range", "Read a range such as 'A1:C5'. A formula not yet calculated is returned as text.",
       [("session", "string"), ("workbook", "integer"), ("sheet", "string"), ("range", "string")], noArgs):
    var rows = newJArray()
    for r in store.book(args, "excel", "workbook").readRange(args.strArg("sheet"), args.strArg("range")):
      var arr = newJArray()
      for c in r: arr.add(c.toJson())
      rows.add(arr)
    %*{"values": rows}

  tool("excel_set_formula", "Set a formula in a cell. The spreadsheet app calculates it when the file is opened.",
       [("session", "string"), ("workbook", "integer"), ("sheet", "string"), ("cell", "string"), ("formula", "string")], noArgs):
    store.book(args, "excel", "workbook").writeCells(args.strArg("sheet"), args.strArg("cell"),
      @[@[Cell(kind: ckFormula, s: args.strArg("formula"))]])
    %*{"ok": true}

  tool("excel_create_table", "Turn a range with a header row into a table.",
       [("session", "string"), ("workbook", "integer"), ("sheet", "string"), ("range", "string")], [("name", "string")]):
    let name = store.book(args, "excel", "workbook").createTable(args.strArg("sheet"), args.strArg("range"), args.strArg("name"))
    %*{"ok": true, "name": name}

  tool("excel_save", "Save the workbook (or save as when a path is given).",
       [("session", "string"), ("workbook", "integer")], [("path", "string")]):
    saveTo(st, store.book(args, "excel", "workbook"), args, ".xlsx")

  # -- documents
  tool("word_create_document", "Create a new document, or open an existing .docx when a path is given.",
       [("session", "string")], [("path", "string")]):
    let s = store.session(args, "word")
    let p = if args.strArg("path").len > 0: loadPackage(checkedPath(st, args.strArg("path"), ".docx")) else: newDocument()
    %*{"document": s.add(p)}

  tool("word_append_heading", "Append a heading (level 1-6).",
       [("session", "string"), ("document", "integer"), ("level", "integer"), ("text", "string")], noArgs):
    store.book(args, "word", "document").appendHeading(args["level"].getInt(), args.strArg("text"))
    %*{"ok": true}

  tool("word_append_paragraph", "Append a paragraph.",
       [("session", "string"), ("document", "integer"), ("text", "string")], noArgs):
    store.book(args, "word", "document").appendParagraph(args.strArg("text"))
    %*{"ok": true}

  tool("word_append_table", "Append a table from a 2D array.",
       [("session", "string"), ("document", "integer"), ("rows", "array")], [("header_row", "boolean")]):
    var rows: seq[seq[string]]
    for rn in args["rows"]:
      var row: seq[string]
      for c in rn: row.add(if c.kind == JString: c.getStr() else: $c)
      rows.add(row)
    store.book(args, "word", "document").appendTable(rows, args.flag("header_row", true))
    %*{"ok": true, "rows": rows.len}

  tool("word_replace_all", "Replace all occurrences of text.",
       [("session", "string"), ("document", "integer"), ("find", "string"), ("replace", "string")], [("match_case", "boolean")]):
    let n = store.book(args, "word", "document").replaceAll(args.strArg("find"), args.strArg("replace"), args.flag("match_case"))
    %*{"replaced": n > 0, "count": n}

  readTool("word_read_text", "Read the plain text of the document.",
       [("session", "string"), ("document", "integer")], noArgs):
    %*{"text": store.book(args, "word", "document").documentText()}

  tool("word_save", "Save the document (or save as when a path is given).",
       [("session", "string"), ("document", "integer")], [("path", "string")]):
    saveTo(st, store.book(args, "word", "document"), args, ".docx")

  # -- presentations
  tool("ppt_create_presentation", "Create a new presentation, or open an existing .pptx when a path is given.",
       [("session", "string")], [("path", "string")]):
    let s = store.session(args, "ppt")
    let p = if args.strArg("path").len > 0: loadPackage(checkedPath(st, args.strArg("path"), ".pptx")) else: newPresentation()
    %*{"presentation": s.add(p)}

  tool("ppt_add_slide", "Add a slide (layout: title, title_content, section, two_content, blank).",
       [("session", "string"), ("presentation", "integer")], [("layout", "string"), ("title", "string"), ("body_lines", "array")]):
    var lines: seq[string]
    if args.hasKey("body_lines") and args["body_lines"].kind == JArray:
      for l in args["body_lines"]:
        if l.kind == JString: lines.add(l.getStr())
    let idx = store.book(args, "ppt", "presentation").addSlide(args.strArg("layout", "title_content"), args.strArg("title"), lines)
    %*{"slide": idx}

  tool("ppt_set_notes", "Set the speaker notes of a slide.",
       [("session", "string"), ("presentation", "integer"), ("slide", "integer"), ("notes", "string")], noArgs):
    store.book(args, "ppt", "presentation").setNotes(args["slide"].getInt(), args.strArg("notes"))
    %*{"ok": true}

  tool("ppt_save", "Save the presentation (or save as when a path is given).",
       [("session", "string"), ("presentation", "integer")], [("path", "string")]):
    saveTo(st, store.book(args, "ppt", "presentation"), args, ".pptx")

  for (name, what) in [("office_dismiss_modal", "Dismissing an Office dialog"), ("excel_calculate", "Recalculating formulas"),
                       ("excel_create_chart", "Creating a chart"), ("excel_move_chart", "Moving a chart"),
                       ("excel_copy_range", "Copying a range as a spreadsheet"), ("excel_copy_chart", "Copying a chart"),
                       ("excel_export_pdf", "Exporting a workbook to PDF"), ("word_paste_special", "Paste special"),
                       ("word_update_toc", "Updating a table of contents"), ("word_export_pdf", "Exporting a document to PDF"),
                       ("ppt_paste_clipboard", "Pasting onto a slide"), ("ppt_export_pdf", "Exporting slides to PDF")]:
    unsupported(mcp, name, what)
