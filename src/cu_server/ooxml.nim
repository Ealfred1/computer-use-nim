## Read and write .xlsx, .docx and .pptx files directly, for systems without the
## Office app. Opening an existing file keeps every part that is not edited.

import std/[algorithm, math, os, strutils, tables, unicode, xmlparser, xmltree, parsexml, strtabs]
import zippy/ziparchives
import zippy/ziparchives_v1 as zipv1

type
  Package* = ref object
    parts*: OrderedTable[string, string]
    path*: string
    readOnly*: bool

  CellKind* = enum ckEmpty, ckString, ckNumber, ckBool, ckError, ckFormula
  Cell* = object
    kind*: CellKind
    s*: string
    n*: float
    b*: bool

const
  XmlHead = "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n"
  MainNs = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
  RelNs = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
  PkgRelNs = "http://schemas.openxmlformats.org/package/2006/relationships"
  CtBase = "application/vnd.openxmlformats-officedocument."
  RelBase = RelNs & "/"

# -- package and XML helpers ---------------------------------------------------

proc parsePart*(text: string): XmlNode =
  parseXml(text, {reportWhitespace, reportComments})

proc serialize*(n: XmlNode): string =
  result = XmlHead
  result.add(n, indent = 0, indWidth = 0, addNewLines = false)

proc xml*(p: Package, name: string): XmlNode =
  if name notin p.parts:
    raise newException(ValueError, "This file is missing the part " & name)
  parsePart(p.parts[name])

proc put*(p: Package, name: string, n: XmlNode) =
  p.parts[name] = serialize(n)

proc esc*(s: string): string =
  ## Escape for XML and drop control characters Office refuses to open.
  for c in s:
    case c
    of '&': result.add("&amp;")
    of '<': result.add("&lt;")
    of '>': result.add("&gt;")
    of '"': result.add("&quot;")
    of '\x00' .. '\x08', '\x0B', '\x0C', '\x0E' .. '\x1F': discard
    else: result.add(c)

proc loadPackage*(path: string, readOnly = false): Package =
  result = Package(path: path, readOnly: readOnly)
  let reader = openZipArchive(path)
  defer: reader.close()
  var total = 0
  for name in reader.walkFiles:
    if name.endsWith("/"): continue
    let data = reader.extractFile(name)
    total += data.len
    if total > 256 * 1024 * 1024:
      raise newException(ValueError, "That file unpacks to more than 256 MB; refusing to load it.")
    result.parts[name] = data

proc save*(p: Package, path: string) =
  ## Write beside the target first, so a failure never leaves a half file.
  let archive = zipv1.ZipArchive()
  for name, data in p.parts:
    archive.contents[name] = zipv1.ArchiveEntry(kind: zipv1.ekFile, contents: data)
  let tmp = path & ".writing"
  zipv1.writeZipArchive(archive, tmp)
  moveFile(tmp, path)

proc empty(n: XmlNode) =
  while n.len > 0: n.delete(n.len - 1)

proc kids*(n: XmlNode, tag: string): seq[XmlNode] =
  for c in n:
    if c.kind == xnElement and c.tag == tag: result.add(c)

proc kid*(n: XmlNode, tag: string): XmlNode =
  for c in n:
    if c.kind == xnElement and c.tag == tag: return c

proc descend*(n: XmlNode, tag: string, into: var seq[XmlNode]) =
  for c in n:
    if c.kind != xnElement: continue
    if c.tag == tag: into.add(c)
    else: descend(c, tag, into)

proc all*(n: XmlNode, tag: string): seq[XmlNode] = descend(n, tag, result)

proc element*(tag: string, attrs: openArray[(string, string)] = [], text = ""): XmlNode =
  result = newElement(tag)
  if attrs.len > 0:
    result.attrs = attrs.toXmlAttributes
  if text.len > 0:
    result.add(newText(text))

proc fragment*(markup: string): XmlNode =
  ## Parse markup that uses namespace prefixes already declared on the root.
  parsePart(markup)

proc relsName(part: string): string =
  let (dir, name) = (part.rsplit('/', 1)[0], part.rsplit('/', 1)[^1])
  if '/' in part: dir & "/_rels/" & name & ".rels" else: "_rels/" & part & ".rels"

proc resolveTarget(part, target: string): string =
  if target.startsWith("/"): return target[1 .. ^1]
  var segs = part.split('/')
  segs.setLen(segs.len - 1)
  for s in target.split('/'):
    if s == "..":
      if segs.len > 0: segs.setLen(segs.len - 1)
    elif s != ".": segs.add(s)
  segs.join("/")

proc relations*(p: Package, part: string): seq[tuple[id, kind, target: string]] =
  let rn = relsName(part)
  if rn notin p.parts: return
  for r in p.xml(rn).kids("Relationship"):
    let external = r.attr("TargetMode") == "External"
    result.add((r.attr("Id"), r.attr("Type").rsplit('/', 1)[^1],
                (if external: r.attr("Target") else: resolveTarget(part, r.attr("Target")))))

proc addRelation*(p: Package, part, kind, target: string): string =
  ## `target` is relative to the folder of `part`.
  let rn = relsName(part)
  var root =
    if rn in p.parts: p.xml(rn)
    else: element("Relationships", [("xmlns", PkgRelNs)])
  var used = 0
  for r in root.kids("Relationship"):
    let id = r.attr("Id")
    if id.startsWith("rId"):
      try: used = max(used, parseInt(id[3 .. ^1]))
      except ValueError: discard
  result = "rId" & $(used + 1)
  root.add(element("Relationship", [("Id", result), ("Type", RelBase & kind), ("Target", target)]))
  p.put(rn, root)

proc addContentType*(p: Package, part, contentType: string) =
  var root = p.xml("[Content_Types].xml")
  for o in root.kids("Override"):
    if o.attr("PartName") == "/" & part: return
  root.add(element("Override", [("PartName", "/" & part), ("ContentType", contentType)]))
  p.put("[Content_Types].xml", root)

proc contentTypes(overrides: openArray[(string, string)]): string =
  result = XmlHead & "<Types xmlns=\"http://schemas.openxmlformats.org/package/2006/content-types\">" &
    "<Default Extension=\"rels\" ContentType=\"application/vnd.openxmlformats-package.relationships+xml\"/>" &
    "<Default Extension=\"xml\" ContentType=\"application/xml\"/>"
  for (name, ct) in overrides:
    result.add("<Override PartName=\"/" & name & "\" ContentType=\"" & CtBase & ct & "+xml\"/>")
  result.add("</Types>")

proc rels(items: openArray[(string, string)]): string =
  result = XmlHead & "<Relationships xmlns=\"" & PkgRelNs & "\">"
  var i = 0
  for (kind, target) in items:
    inc i
    result.add("<Relationship Id=\"rId" & $i & "\" Type=\"" & RelBase & kind & "\" Target=\"" & target & "\"/>")
  result.add("</Relationships>")

# -- spreadsheets ----------------------------------------------------------------

proc parseCellRef*(s: string): tuple[col, row: int] =
  var i = 0
  let t = s.strip().replace("$", "").toUpperAscii()
  while i < t.len and t[i] in {'A' .. 'Z'}:
    result.col = result.col * 26 + (ord(t[i]) - ord('A') + 1)
    inc i
  if i == 0 or i >= t.len:
    raise newException(ValueError, "Not a cell reference: " & s)
  result.row = parseInt(t[i .. ^1])
  if result.col > 16384 or result.row < 1 or result.row > 1_048_576:
    raise newException(ValueError, "Cell reference is outside the sheet: " & s)

proc colName*(col: int): string =
  var c = col
  while c > 0:
    dec c
    result.insert($chr(ord('A') + c mod 26), 0)
    c = c div 26

proc parseRange*(s: string): tuple[c1, r1, c2, r2: int] =
  let p = s.split(':')
  let a = parseCellRef(p[0])
  let b = if p.len > 1: parseCellRef(p[1]) else: a
  (min(a.col, b.col), min(a.row, b.row), max(a.col, b.col), max(a.row, b.row))

proc newWorkbook*(): Package =
  result = Package()
  result.parts["[Content_Types].xml"] = contentTypes([
    ("xl/workbook.xml", "spreadsheetml.sheet.main"),
    ("xl/worksheets/sheet1.xml", "spreadsheetml.worksheet"),
    ("xl/styles.xml", "spreadsheetml.styles")])
  result.parts["_rels/.rels"] = rels([("officeDocument", "xl/workbook.xml")])
  result.parts["xl/workbook.xml"] = XmlHead & "<workbook xmlns=\"" & MainNs & "\" xmlns:r=\"" & RelNs &
    "\"><sheets><sheet name=\"Sheet1\" sheetId=\"1\" r:id=\"rId1\"/></sheets></workbook>"
  result.parts["xl/_rels/workbook.xml.rels"] = rels([("worksheet", "worksheets/sheet1.xml"), ("styles", "styles.xml")])
  result.parts["xl/worksheets/sheet1.xml"] = XmlHead & "<worksheet xmlns=\"" & MainNs & "\" xmlns:r=\"" & RelNs &
    "\"><sheetData/></worksheet>"
  result.parts["xl/styles.xml"] = XmlHead & "<styleSheet xmlns=\"" & MainNs & "\">" &
    "<fonts count=\"1\"><font><sz val=\"11\"/><name val=\"Calibri\"/></font></fonts>" &
    "<fills count=\"2\"><fill><patternFill patternType=\"none\"/></fill><fill><patternFill patternType=\"gray125\"/></fill></fills>" &
    "<borders count=\"1\"><border><left/><right/><top/><bottom/><diagonal/></border></borders>" &
    "<cellStyleXfs count=\"1\"><xf numFmtId=\"0\" fontId=\"0\" fillId=\"0\" borderId=\"0\"/></cellStyleXfs>" &
    "<cellXfs count=\"1\"><xf numFmtId=\"0\" fontId=\"0\" fillId=\"0\" borderId=\"0\" xfId=\"0\"/></cellXfs>" &
    "<cellStyles count=\"1\"><cellStyle name=\"Normal\" xfId=\"0\" builtinId=\"0\"/></cellStyles>" &
    "</styleSheet>"

proc sheets*(p: Package): seq[tuple[name, part: string]] =
  let rl = p.relations("xl/workbook.xml")
  for s in p.xml("xl/workbook.xml").kid("sheets").kids("sheet"):
    for r in rl:
      if r.id == s.attr("r:id"): result.add((s.attr("name"), r.target))

proc sheetPart*(p: Package, name: string): string =
  var names: seq[string]
  for s in p.sheets():
    if name.len == 0 or cmpIgnoreCase(s.name, name) == 0: return s.part  # no name: first sheet
    names.add(s.name)
  raise newException(ValueError, "No sheet called '" & name & "'. Sheets: " & names.join(", "))

proc sharedStrings(p: Package): seq[string] =
  if "xl/sharedStrings.xml" notin p.parts: return
  for si in p.xml("xl/sharedStrings.xml").kids("si"):
    var s = ""
    for t in si.all("t"): s.add(t.innerText)
    result.add(s)

proc readRange*(p: Package, sheet, rangeRef: string): seq[seq[Cell]] =
  let (c1, r1, c2, r2) = parseRange(rangeRef)
  if (c2 - c1 + 1) * (r2 - r1 + 1) > 200_000:
    raise newException(ValueError, "That range is too large; read at most 200,000 cells at a time.")
  result = newSeq[seq[Cell]](r2 - r1 + 1)
  for row in result.mitems: row = newSeq[Cell](c2 - c1 + 1)
  let shared = p.sharedStrings()
  for row in p.xml(p.sheetPart(sheet)).kid("sheetData").kids("row"):
    for c in row.kids("c"):
      let at = parseCellRef(c.attr("r"))
      if at.col < c1 or at.col > c2 or at.row < r1 or at.row > r2: continue
      let t = c.attr("t")
      let v = if c.kid("v") != nil: c.kid("v").innerText else: ""
      var cell: Cell
      if t == "inlineStr":
        var s = ""
        for x in c.all("t"): s.add(x.innerText)
        cell = Cell(kind: ckString, s: s)
      elif v.len == 0:
        if c.kid("f") != nil: cell = Cell(kind: ckFormula, s: "=" & c.kid("f").innerText)
      elif t == "s": cell = Cell(kind: ckString, s: shared[parseInt(v)])
      elif t == "str": cell = Cell(kind: ckString, s: v)
      elif t == "b": cell = Cell(kind: ckBool, b: v == "1")
      elif t == "e": cell = Cell(kind: ckError, s: v)
      else: cell = Cell(kind: ckNumber, n: parseFloat(v))
      result[at.row - r1][at.col - c1] = cell

proc findOrInsert(parent: XmlNode, tag: string, key: int,
                  keyOf: proc(n: XmlNode): int {.gcsafe.}, make: proc(): XmlNode {.gcsafe.}): XmlNode =
  ## Sheet rows and cells must stay in ascending order.
  var i = 0
  while i < parent.len:
    let c = parent[i]
    if c.kind == xnElement and c.tag == tag:
      let k = keyOf(c)
      if k == key: return c
      if k > key: break
    inc i
  result = make()
  parent.insert(result, i)

proc setCell(data: XmlNode, col, row: int, cell: Cell) =
  let rowNode = findOrInsert(data, "row", row,
    proc(n: XmlNode): int = parseInt(n.attr("r")),
    proc(): XmlNode = element("row", [("r", $row)]))
  let name = colName(col) & $row
  let c = findOrInsert(rowNode, "c", col,
    proc(n: XmlNode): int = parseCellRef(n.attr("r")).col,
    proc(): XmlNode = element("c", [("r", name)]))
  let style = c.attr("s")
  c.empty()
  var attrs = @[("r", name)]
  if style.len > 0: attrs.add(("s", style))
  case cell.kind
  of ckEmpty: discard
  of ckString:
    attrs.add(("t", "inlineStr"))
    let t = element("t", [("xml:space", "preserve")])
    t.add(newText(cell.s))
    let holder = element("is")
    holder.add(t)
    c.add(holder)
  of ckNumber:
    let text = if cell.n == trunc(cell.n) and abs(cell.n) < 1e15: $int64(cell.n) else: $cell.n
    c.add(element("v", text = text))
  of ckBool:
    attrs.add(("t", "b"))
    c.add(element("v", text = if cell.b: "1" else: "0"))
  of ckError:
    attrs.add(("t", "e"))
    c.add(element("v", text = cell.s))
  of ckFormula:
    c.add(element("f", text = cell.s.strip(trailing = false, chars = {'='})))
  c.attrs = attrs.toXmlAttributes

proc recalcOnOpen(p: Package) =
  ## No app here to evaluate formulas, so ask Excel to do it when the file opens.
  var wb = p.xml("xl/workbook.xml")
  var calc = wb.kid("calcPr")
  if calc == nil:
    calc = element("calcPr", [("calcId", "0")])
    var at = 0
    for i in 0 ..< wb.len:
      if wb[i].kind == xnElement and wb[i].tag in ["sheets", "definedNames", "externalReferences"]: at = i + 1
    wb.insert(calc, at)
  if calc.attrs == nil: calc.attrs = newStringTable()
  calc.attrs["fullCalcOnLoad"] = "1"
  p.put("xl/workbook.xml", wb)

proc writeCells*(p: Package, sheet, startCell: string, grid: seq[seq[Cell]]) =
  let part = p.sheetPart(sheet)
  let start = parseCellRef(startCell)
  var ws = p.xml(part)
  let data = ws.kid("sheetData")
  var formulas = false
  for r, row in grid:
    for c, cell in row:
      if cell.kind == ckFormula: formulas = true
      setCell(data, start.col + c, start.row + r, cell)
  # The used-range hint would now be stale.
  for i in countdown(ws.len - 1, 0):
    if ws[i].kind == xnElement and ws[i].tag == "dimension": ws.delete(i)
  p.put(part, ws)
  if formulas: p.recalcOnOpen()

proc createTable*(p: Package, sheet, rangeRef, name: string): string =
  let part = p.sheetPart(sheet)
  let (c1, r1, c2, r2) = parseRange(rangeRef)
  if r2 <= r1:
    raise newException(ValueError, "A table needs a header row and at least one data row.")
  var id = 1
  while "xl/tables/table" & $id & ".xml" in p.parts: inc id
  result = if name.len > 0: name.replace(" ", "_") else: "Table" & $id
  let header = p.readRange(sheet, colName(c1) & $r1 & ":" & colName(c2) & $r1)[0]
  var names: seq[string]
  var fixes: seq[Cell]
  for i, cell in header:
    var h = case cell.kind
      of ckString: cell.s
      of ckNumber: $cell.n
      else: ""
    if h.len == 0: h = "Column" & $(i + 1)
    var unique = h
    var n = 2
    while unique in names:
      unique = h & $n
      inc n
    names.add(unique)
    fixes.add(Cell(kind: ckString, s: unique))
  p.writeCells(sheet, colName(c1) & $r1, @[fixes])   # headers must be unique text
  let span = colName(c1) & $r1 & ":" & colName(c2) & $r2
  var t = XmlHead & "<table xmlns=\"" & MainNs & "\" id=\"" & $id & "\" name=\"" & esc(result) &
    "\" displayName=\"" & esc(result) & "\" ref=\"" & span & "\"><autoFilter ref=\"" & span &
    "\"/><tableColumns count=\"" & $names.len & "\">"
  for i, n in names: t.add("<tableColumn id=\"" & $(i + 1) & "\" name=\"" & esc(n) & "\"/>")
  t.add("</tableColumns><tableStyleInfo name=\"TableStyleMedium2\" showRowStripes=\"1\"/></table>")
  let tablePart = "xl/tables/table" & $id & ".xml"
  p.parts[tablePart] = t
  p.addContentType(tablePart, CtBase & "spreadsheetml.table+xml")
  let rid = p.addRelation(part, "table", "../tables/table" & $id & ".xml")
  var ws = p.xml(part)
  if ws.attr("xmlns:r").len == 0: ws.attrs["xmlns:r"] = RelNs
  var list = ws.kid("tableParts")
  if list == nil:
    list = element("tableParts", [("count", "0")])
    var at = ws.len
    for i in 0 ..< ws.len:
      if ws[i].kind == xnElement and ws[i].tag == "extLst": at = i
    ws.insert(list, at)
  list.add(element("tablePart", [("r:id", rid)]))
  list.attrs["count"] = $list.kids("tablePart").len
  p.put(part, ws)

# -- documents -------------------------------------------------------------------

const WordNs = "http://schemas.openxmlformats.org/wordprocessingml/2006/main"

proc headingStyle(level: int): string =
  const sizes = [32, 28, 26, 24, 22, 22]
  "<w:style w:type=\"paragraph\" w:styleId=\"Heading" & $level & "\"><w:name w:val=\"heading " & $level &
  "\"/><w:basedOn w:val=\"Normal\"/><w:next w:val=\"Normal\"/><w:qFormat/><w:pPr><w:keepNext/><w:spacing w:before=\"240\" w:after=\"80\"/>" &
  "<w:outlineLvl w:val=\"" & $(level - 1) & "\"/></w:pPr><w:rPr><w:b/><w:color w:val=\"1F3864\"/><w:sz w:val=\"" &
  $sizes[level - 1] & "\"/></w:rPr></w:style>"

proc newDocument*(): Package =
  result = Package()
  result.parts["[Content_Types].xml"] = contentTypes([
    ("word/document.xml", "wordprocessingml.document.main"),
    ("word/styles.xml", "wordprocessingml.styles")])
  result.parts["_rels/.rels"] = rels([("officeDocument", "word/document.xml")])
  result.parts["word/_rels/document.xml.rels"] = rels([("styles", "styles.xml")])
  var styles = XmlHead & "<w:styles xmlns:w=\"" & WordNs & "\">" &
    "<w:style w:type=\"paragraph\" w:default=\"1\" w:styleId=\"Normal\"><w:name w:val=\"Normal\"/><w:pPr><w:spacing w:after=\"160\"/></w:pPr><w:rPr><w:sz w:val=\"22\"/></w:rPr></w:style>"
  for i in 1 .. 6: styles.add(headingStyle(i))
  result.parts["word/styles.xml"] = styles & "</w:styles>"
  result.parts["word/document.xml"] = XmlHead & "<w:document xmlns:w=\"" & WordNs &
    "\"><w:body><w:sectPr><w:pgSz w:w=\"11906\" w:h=\"16838\"/><w:pgMar w:top=\"1440\" w:right=\"1440\" w:bottom=\"1440\" w:left=\"1440\" w:header=\"708\" w:footer=\"708\" w:gutter=\"0\"/></w:sectPr></w:body></w:document>"

proc addBlock(p: Package, markup: string) =
  var doc = p.xml("word/document.xml")
  let body = doc.kid("w:body")
  var at = body.len
  for i in 0 ..< body.len:
    if body[i].kind == xnElement and body[i].tag == "w:sectPr": at = i
  let holder = fragment("<x xmlns:w=\"" & WordNs & "\">" & markup & "</x>")
  for c in holder:
    body.insert(c, at)
    inc at
  p.put("word/document.xml", doc)

proc runs(text: string): string =
  let lines: seq[string] = strutils.split(text.replace("\r", ""), '\n')
  for i, line in lines:
    if i > 0: result.add("<w:r><w:br/></w:r>")
    let pieces: seq[string] = strutils.split(line, '\t')
    for j, piece in pieces:
      if j > 0: result.add("<w:r><w:tab/></w:r>")
      if piece.len > 0: result.add("<w:r><w:t xml:space=\"preserve\">" & esc(piece) & "</w:t></w:r>")

proc appendParagraph*(p: Package, text: string) =
  p.addBlock("<w:p>" & runs(text) & "</w:p>")

proc appendHeading*(p: Package, level: int, text: string) =
  let lv = clamp(level, 1, 6)
  if "word/styles.xml" in p.parts and ("w:styleId=\"Heading" & $lv & "\"") notin p.parts["word/styles.xml"]:
    let styles = p.parts["word/styles.xml"]
    let at = styles.rfind("</w:styles>")
    if at >= 0: p.parts["word/styles.xml"] = styles[0 ..< at] & headingStyle(lv) & styles[at .. ^1]
  p.addBlock("<w:p><w:pPr><w:pStyle w:val=\"Heading" & $lv & "\"/></w:pPr>" & runs(text) & "</w:p>")

proc appendTable*(p: Package, rows: seq[seq[string]], headerRow = true) =
  var cols = 0
  for r in rows: cols = max(cols, r.len)
  if cols == 0:
    raise newException(ValueError, "A table needs at least one cell.")
  var t = "<w:tbl><w:tblPr><w:tblW w:w=\"5000\" w:type=\"pct\"/><w:tblBorders>"
  for side in ["top", "left", "bottom", "right", "insideH", "insideV"]:
    t.add("<w:" & side & " w:val=\"single\" w:sz=\"4\" w:space=\"0\" w:color=\"A6A6A6\"/>")
  t.add("</w:tblBorders></w:tblPr><w:tblGrid>")
  for _ in 0 ..< cols: t.add("<w:gridCol w:w=\"" & $(9000 div cols) & "\"/>")
  t.add("</w:tblGrid>")
  for i, r in rows:
    t.add("<w:tr>")
    if headerRow and i == 0: t.add("<w:trPr><w:tblHeader/></w:trPr>")
    for c in 0 ..< cols:
      var cell = runs(if c < r.len: r[c] else: "")
      if headerRow and i == 0: cell = cell.replace("<w:r><w:t", "<w:r><w:rPr><w:b/></w:rPr><w:t")
      t.add("<w:tc><w:p>" & cell & "</w:p></w:tc>")
    t.add("</w:tr>")
  # Word needs a paragraph after a table.
  p.addBlock(t & "</w:tbl><w:p/>")

proc paragraphText(para: XmlNode): string =
  for n in para.all("w:r"):
    for c in n:
      if c.kind != xnElement: continue
      case c.tag
      of "w:t": result.add(c.innerText)
      of "w:tab": result.add('\t')
      of "w:br": result.add('\n')
      else: discard

proc documentText*(p: Package): string =
  var lines: seq[string]
  for blk in p.xml("word/document.xml").kid("w:body"):
    if blk.kind != xnElement: continue
    if blk.tag == "w:p": lines.add(paragraphText(blk))
    elif blk.tag == "w:tbl":
      for tr in blk.kids("w:tr"):
        var cells: seq[string]
        for tc in tr.kids("w:tc"):
          var text: seq[string]
          for para in tc.all("w:p"): text.add(paragraphText(para))
          cells.add(text.join(" "))
        lines.add(cells.join("\t"))
  lines.join("\n")

proc replaceAll*(p: Package, find, repl: string, matchCase: bool): int =
  ## Text is often split over several runs, so match across the whole paragraph
  ## and put the replacement in the run where each match starts.
  if find.len == 0:
    raise newException(ValueError, "Nothing to find.")
  var doc = p.xml("word/document.xml")
  let needle = if matchCase: find else: unicode.toLower(find)
  for para in doc.all("w:p"):
    let texts = para.all("w:t")
    var full = ""
    var owner: seq[int]
    for i, t in texts:
      let s = t.innerText
      full.add(s)
      for _ in 0 ..< s.len: owner.add(i)
    let hay = if matchCase: full else: unicode.toLower(full)
    if hay.len != full.len: continue    # case folding changed byte offsets
    var outs = newSeq[string](texts.len)
    var i = 0
    var hits = 0
    while i < full.len:
      if hay.continuesWith(needle, i):
        outs[owner[i]].add(repl)
        i += needle.len
        inc hits
      else:
        outs[owner[i]].add(full[i])
        inc i
    if hits == 0: continue
    result += hits
    for k, t in texts:
      t.empty()
      t.add(newText(outs[k]))
      if t.attrs == nil: t.attrs = newStringTable()
      t.attrs["xml:space"] = "preserve"
  if result > 0: p.put("word/document.xml", doc)

# -- presentations -----------------------------------------------------------------

const
  DrawNs = "http://schemas.openxmlformats.org/drawingml/2006/main"
  SlideNs = "http://schemas.openxmlformats.org/presentationml/2006/main"
  Decl = " xmlns:a=\"" & DrawNs & "\" xmlns:r=\"" & RelNs & "\" xmlns:p=\"" & SlideNs & "\""
  Tree = "<p:nvGrpSpPr><p:cNvPr id=\"1\" name=\"\"/><p:cNvGrpSpPr/><p:nvPr/></p:nvGrpSpPr><p:grpSpPr/>"
  ClrMap = "<p:clrMap bg1=\"lt1\" tx1=\"dk1\" bg2=\"lt2\" tx2=\"dk2\" accent1=\"accent1\" accent2=\"accent2\" accent3=\"accent3\" accent4=\"accent4\" accent5=\"accent5\" accent6=\"accent6\" hlink=\"hlink\" folHlink=\"folHlink\"/>"

proc theme(): string =
  result = XmlHead & "<a:theme xmlns:a=\"" & DrawNs & "\" name=\"Plain\"><a:themeElements><a:clrScheme name=\"Plain\">"
  for (n, v) in [("dk1", "000000"), ("lt1", "FFFFFF"), ("dk2", "1F3864"), ("lt2", "F2F2F2"),
                 ("accent1", "2F5597"), ("accent2", "C55A11"), ("accent3", "7F7F7F"), ("accent4", "BF8F00"),
                 ("accent5", "2E75B6"), ("accent6", "548235"), ("hlink", "0563C1"), ("folHlink", "954F72")]:
    result.add("<a:" & n & "><a:srgbClr val=\"" & v & "\"/></a:" & n & ">")
  result.add("</a:clrScheme><a:fontScheme name=\"Plain\">")
  for kind in ["majorFont", "minorFont"]:
    result.add("<a:" & kind & "><a:latin typeface=\"Calibri\"/><a:ea typeface=\"\"/><a:cs typeface=\"\"/></a:" & kind & ">")
  let fill = "<a:solidFill><a:schemeClr val=\"phClr\"/></a:solidFill>"
  let line = "<a:ln w=\"9525\">" & fill & "</a:ln>"
  let effect = "<a:effectStyle><a:effectLst/></a:effectStyle>"
  result.add("</a:fontScheme><a:fmtScheme name=\"Plain\"><a:fillStyleLst>" & fill.repeat(3) &
    "</a:fillStyleLst><a:lnStyleLst>" & line.repeat(3) & "</a:lnStyleLst><a:effectStyleLst>" & effect.repeat(3) &
    "</a:effectStyleLst><a:bgFillStyleLst>" & fill.repeat(3) &
    "</a:bgFillStyleLst></a:fmtScheme></a:themeElements></a:theme>")

proc shape(id: int, name, ph: string, x, y, w, h: int, paragraphs: string): string =
  result = "<p:sp><p:nvSpPr><p:cNvPr id=\"" & $id & "\" name=\"" & name & "\"/><p:cNvSpPr><a:spLocks noGrp=\"1\"/></p:cNvSpPr><p:nvPr><p:ph" &
    ph & "/></p:nvPr></p:nvSpPr><p:spPr>"
  if w > 0:
    result.add("<a:xfrm><a:off x=\"" & $x & "\" y=\"" & $y & "\"/><a:ext cx=\"" & $w & "\" cy=\"" & $h &
      "\"/></a:xfrm><a:prstGeom prst=\"rect\"><a:avLst/></a:prstGeom>")
  result.add("</p:spPr><p:txBody><a:bodyPr><a:normAutofit/></a:bodyPr><a:lstStyle/>" & paragraphs & "</p:txBody></p:sp>")

proc paras(lines: openArray[string], bullets = true): string =
  let props = if bullets: "" else: "<a:pPr marL=\"0\" indent=\"0\"><a:buNone/></a:pPr>"
  for l in lines:
    result.add("<a:p>" & props & "<a:r><a:rPr lang=\"en-US\"/><a:t>" & esc(l) & "</a:t></a:r></a:p>")
  if result.len == 0: result = "<a:p><a:endParaRPr lang=\"en-US\"/></a:p>"

const
  SlideW = 12192000
  SlideH = 6858000
  Layouts = [("title", "Title Slide"), ("obj", "Title and Content"), ("secHead", "Section Header"),
             ("twoObj", "Two Content"), ("blank", "Blank")]

proc layoutShapes(kind: string, title: string, body: openArray[string]): string =
  let t = paras(if title.len > 0: @[title] else: @[])
  case kind
  of "title", "secHead":
    result = shape(2, "Title", " type=\"" & (if kind == "title": "ctrTitle" else: "title") & "\"",
                   914400, 1900000, SlideW - 1828800, 1600000, t)
    result.add(shape(3, "Text", " type=\"" & (if kind == "title": "subTitle" else: "body") & "\" idx=\"1\"",
                     914400, 3700000, SlideW - 1828800, 1400000, paras(body, bullets = false)))
  of "obj", "twoObj":
    result = shape(2, "Title", " type=\"title\"", 838200, 365125, SlideW - 1676400, 1100000, t)
    if kind == "obj":
      result.add(shape(3, "Content", " idx=\"1\"", 838200, 1700000, SlideW - 1676400, 4400000, paras(body)))
    else:
      let half = (body.len + 1) div 2
      result.add(shape(3, "Left", " sz=\"half\" idx=\"1\"", 838200, 1700000, 5100000, 4400000, paras(body[0 ..< half])))
      result.add(shape(4, "Right", " sz=\"half\" idx=\"2\"", 6250000, 1700000, 5100000, 4400000, paras(body[half ..< body.len])))
  else: discard

proc newPresentation*(): Package =
  result = Package()
  var types = @[("ppt/presentation.xml", "presentationml.presentation.main"),
                ("ppt/slideMasters/slideMaster1.xml", "presentationml.slideMaster"),
                ("ppt/notesMasters/notesMaster1.xml", "presentationml.notesMaster"),
                ("ppt/theme/theme1.xml", "theme"), ("ppt/theme/theme2.xml", "theme")]
  for i in 1 .. Layouts.len:
    types.add(("ppt/slideLayouts/slideLayout" & $i & ".xml", "presentationml.slideLayout"))
  result.parts["[Content_Types].xml"] = contentTypes(types)
  result.parts["_rels/.rels"] = rels([("officeDocument", "ppt/presentation.xml")])
  result.parts["ppt/presentation.xml"] = XmlHead & "<p:presentation" & Decl &
    "><p:sldMasterIdLst><p:sldMasterId id=\"2147483648\" r:id=\"rId1\"/></p:sldMasterIdLst>" &
    "<p:notesMasterIdLst><p:notesMasterId r:id=\"rId2\"/></p:notesMasterIdLst><p:sldIdLst></p:sldIdLst>" &
    "<p:sldSz cx=\"" & $SlideW & "\" cy=\"" & $SlideH & "\"/><p:notesSz cx=\"6858000\" cy=\"9144000\"/></p:presentation>"
  result.parts["ppt/_rels/presentation.xml.rels"] = rels([("slideMaster", "slideMasters/slideMaster1.xml"),
    ("notesMaster", "notesMasters/notesMaster1.xml"), ("theme", "theme/theme1.xml")])
  result.parts["ppt/theme/theme1.xml"] = theme()
  result.parts["ppt/theme/theme2.xml"] = theme()

  var master = XmlHead & "<p:sldMaster" & Decl & "><p:cSld><p:bg><p:bgPr><a:solidFill><a:schemeClr val=\"bg1\"/></a:solidFill><a:effectLst/></p:bgPr></p:bg><p:spTree>" & Tree &
    shape(2, "Title", " type=\"title\"", 838200, 365125, SlideW - 1676400, 1100000, paras(@[])) &
    shape(3, "Body", " type=\"body\" idx=\"1\"", 838200, 1700000, SlideW - 1676400, 4400000, paras(@[])) &
    "</p:spTree></p:cSld>" & ClrMap & "<p:sldLayoutIdLst>"
  var masterRels: seq[(string, string)]
  for i in 1 .. Layouts.len:
    master.add("<p:sldLayoutId id=\"" & $(2147483648'i64 + i) & "\" r:id=\"rId" & $i & "\"/>")
    masterRels.add(("slideLayout", "../slideLayouts/slideLayout" & $i & ".xml"))
  let lvl = "<a:lvl1pPr><a:defRPr sz=\""
  master.add("</p:sldLayoutIdLst><p:txStyles><p:titleStyle>" & lvl & "4000\"><a:solidFill><a:schemeClr val=\"dk2\"/></a:solidFill><a:latin typeface=\"+mj-lt\"/></a:defRPr></a:lvl1pPr></p:titleStyle>" &
    "<p:bodyStyle><a:lvl1pPr marL=\"285750\" indent=\"-285750\"><a:buChar char=\"•\"/><a:defRPr sz=\"2400\"/></a:lvl1pPr></p:bodyStyle><p:otherStyle/></p:txStyles></p:sldMaster>")
  masterRels.add(("theme", "../theme/theme1.xml"))
  result.parts["ppt/slideMasters/slideMaster1.xml"] = master
  result.parts["ppt/slideMasters/_rels/slideMaster1.xml.rels"] = rels(masterRels)
  for i in 0 ..< Layouts.len:
    let (kind, name) = Layouts[i]
    let n = "ppt/slideLayouts/slideLayout" & $(i + 1) & ".xml"
    result.parts[n] = XmlHead & "<p:sldLayout" & Decl & " type=\"" & kind & "\"><p:cSld name=\"" & name &
      "\"><p:spTree>" & Tree & layoutShapes(kind, "", @[]) & "</p:spTree></p:cSld></p:sldLayout>"
    result.parts["ppt/slideLayouts/_rels/slideLayout" & $(i + 1) & ".xml.rels"] =
      rels([("slideMaster", "../slideMasters/slideMaster1.xml")])
  result.parts["ppt/notesMasters/notesMaster1.xml"] = XmlHead & "<p:notesMaster" & Decl & "><p:cSld><p:spTree>" &
    Tree & "</p:spTree></p:cSld>" & ClrMap & "</p:notesMaster>"
  result.parts["ppt/notesMasters/_rels/notesMaster1.xml.rels"] = rels([("theme", "../theme/theme2.xml")])

proc slideParts*(p: Package): seq[string] =
  let rl = p.relations("ppt/presentation.xml")
  let list = p.xml("ppt/presentation.xml").kid("p:sldIdLst")
  if list == nil: return
  for s in list.kids("p:sldId"):
    for r in rl:
      if r.id == s.attr("r:id"): result.add(r.target)

proc layoutPart(p: Package, kind: string): string =
  var names: seq[string]
  for name in p.parts.keys:
    if name.startsWith("ppt/slideLayouts/") and name.endsWith(".xml"): names.add(name)
  if names.len == 0:
    raise newException(ValueError, "This presentation has no slide layouts.")
  names.sort()
  for name in names:
    if p.xml(name).attr("type") == kind: return name
  names[0]

proc addSlide*(p: Package, layout, title: string, body: seq[string]): int =
  let kind = case layout
    of "title": "title"
    of "section": "secHead"
    of "two_content": "twoObj"
    of "blank": "blank"
    else: "obj"
  var n = 1
  while "ppt/slides/slide" & $n & ".xml" in p.parts: inc n
  let part = "ppt/slides/slide" & $n & ".xml"
  p.parts[part] = XmlHead & "<p:sld" & Decl & "><p:cSld><p:spTree>" & Tree &
    layoutShapes(kind, title, body) & "</p:spTree></p:cSld></p:sld>"
  p.addContentType(part, CtBase & "presentationml.slide+xml")
  discard p.addRelation(part, "slideLayout", "../slideLayouts/" & p.layoutPart(kind).rsplit('/', 1)[^1])
  let rid = p.addRelation("ppt/presentation.xml", "slide", "slides/slide" & $n & ".xml")
  var pres = p.xml("ppt/presentation.xml")
  var list = pres.kid("p:sldIdLst")
  if list == nil:
    list = element("p:sldIdLst")
    var at = 0
    for i in 0 ..< pres.len:
      if pres[i].kind == xnElement and pres[i].tag.endsWith("MasterIdLst"): at = i + 1
    pres.insert(list, at)
  var id = 255
  for s in list.kids("p:sldId"): id = max(id, parseInt(s.attr("id")))
  list.add(element("p:sldId", [("id", $(id + 1)), ("r:id", rid)]))
  p.put("ppt/presentation.xml", pres)
  list.kids("p:sldId").len

proc setNotes*(p: Package, slide: int, notes: string) =
  let slides = p.slideParts()
  if slide < 1 or slide > slides.len:
    raise newException(ValueError, "No slide " & $slide & "; the presentation has " & $slides.len & ".")
  let part = slides[slide - 1]
  var notesPart = ""
  for r in p.relations(part):
    if r.kind == "notesSlide": notesPart = r.target
  if notesPart.len == 0:
    var n = 1
    while "ppt/notesSlides/notesSlide" & $n & ".xml" in p.parts: inc n
    notesPart = "ppt/notesSlides/notesSlide" & $n & ".xml"
    p.parts[notesPart] = ""
    p.addContentType(notesPart, CtBase & "presentationml.notesSlide+xml")
    discard p.addRelation(part, "notesSlide", "../notesSlides/notesSlide" & $n & ".xml")
    discard p.addRelation(notesPart, "slide", "../slides/" & part.rsplit('/', 1)[^1])
    for r in p.relations("ppt/presentation.xml"):
      if r.kind == "notesMaster":
        discard p.addRelation(notesPart, "notesMaster", "../notesMasters/" & r.target.rsplit('/', 1)[^1])
  p.parts[notesPart] = XmlHead & "<p:notes" & Decl & "><p:cSld><p:spTree>" & Tree &
    shape(2, "Notes", " type=\"body\" idx=\"1\"", 685800, 4343400, 5486400, 4114800, paras(notes.split('\n'))) &
    "</p:spTree></p:cSld></p:notes>"
