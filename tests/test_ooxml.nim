import std/[os, strutils, unittest]
import ../src/cu_server/ooxml

let dir = getEnv("CU_OOXML_OUT", getTempDir() / "cu-ooxml")
createDir(dir)

proc str(s: string): Cell = Cell(kind: ckString, s: s)
proc num(n: float): Cell = Cell(kind: ckNumber, n: n)

suite "office files":
  test "spreadsheet: write, save, reopen, edit keeps data":
    let p = newWorkbook()
    p.writeCells("Sheet1", "A1", @[@[str("Item"), str("Price & tax <€>")],
                                   @[str("Tea"), num(3.5)], @[str("Rice"), num(12)]])
    p.writeCells("Sheet1", "B4", @[@[Cell(kind: ckFormula, s: "=SUM(B2:B3)")]])
    discard p.createTable("Sheet1", "A1:B3", "Goods")
    p.save(dir / "a.xlsx")
    let q = loadPackage(dir / "a.xlsx")
    q.writeCells("sheet1", "A3", @[@[str("Beans")]])
    q.writeCells("Sheet1", "C1", @[@[Cell(kind: ckBool, b: true)]])
    q.save(dir / "a.xlsx")
    let g = loadPackage(dir / "a.xlsx").readRange("Sheet1", "A1:C4")
    check g[0][1].s == "Price & tax <€>"
    check g[0][2].b
    check g[1][1].n == 3.5
    check g[2][0].s == "Beans" and g[2][1].n == 12
    check g[3][1].kind == ckFormula and g[3][1].s == "=SUM(B2:B3)"
    expect ValueError: discard q.readRange("Nope", "A1")

  test "document: headings, table, replace across runs, reopen":
    let p = newDocument()
    p.appendHeading(1, "Quarterly report")
    p.appendParagraph("Hello World, hello again.\nSecond line\twith tab")
    p.appendTable(@[@["Name", "Qty"], @["Tea", "3"]])
    p.save(dir / "b.docx")
    let q = loadPackage(dir / "b.docx")
    check q.replaceAll("hello", "Hi", matchCase = false) == 2
    q.save(dir / "b.docx")
    let text = loadPackage(dir / "b.docx").documentText()
    check "Quarterly report" in text
    check "Hi World, Hi again." in text
    check "Second line\twith tab" in text
    check "Name\tQty" in text

  test "presentation: every layout, notes, reopen and append":
    let p = newPresentation()
    check p.addSlide("title", "Deck title", @["Subtitle"]) == 1
    check p.addSlide("title_content", "Points", @["One", "Two"]) == 2
    check p.addSlide("section", "Part two", @[]) == 3
    check p.addSlide("two_content", "Compare", @["a", "b", "c"]) == 4
    p.setNotes(2, "Say hello.\nThen stop.")
    p.save(dir / "c.pptx")
    let q = loadPackage(dir / "c.pptx")
    check q.addSlide("blank", "", @[]) == 5
    q.setNotes(2, "Replaced notes")
    q.save(dir / "c.pptx")
    check loadPackage(dir / "c.pptx").slideParts().len == 5
    expect ValueError: q.setNotes(9, "x")
