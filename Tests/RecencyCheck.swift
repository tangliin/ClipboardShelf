import AppKit
import SQLite3

@main struct RecencyCheck {
    static func check(_ message: String, _ predicate: @autoclosure () throws -> Bool) throws {
        if try !predicate() { fatalError(message) }
    }
    static func children(_ root: NSView) -> [NSView] { [root] + root.subviews.flatMap(children) }
    static func main() throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory); app.finishLaunching()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("recency.sqlite")
        let fixed = Date(timeIntervalSince1970: 1_800_000_000)
        let store = try HistoryStore(url: file, clock: { fixed })
        let old = try store.record("旧收藏", at: fixed.addingTimeInterval(-500))
        try store.setFavorite(id: old, favorite: true, name: "旧别名")
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var panel: HistoryPanel?
        var issues: [Error] = []
        var imported = 0
        let capture = ClipboardCapture(pasteboard: board, onIssue: { issues.append($0) }) { content in
            let id = try store.record(content); imported += 1
            panel?.refresh(afterCopy: id)
        }
        capture.start(); defer { capture.stop() }
        func put(_ text: String) {
            board.clearContents()
            precondition(board.setString(text, forType: .string))
        }
        func top() throws -> Clip { try store.search("", limit: 1, offset: 0)[0] }
        let item = NSPasteboardItem()
        item.setString("secret", forType: .string); item.setString("", forType: .init("org.nspasteboard.ConcealedType"))
        board.clearContents(); precondition(board.writeObjects([item])); precondition(capture.captureChange())
        capture.stop(); put("during pause"); precondition(capture.captureChange())
        capture.start(); precondition(capture.captureChange())
        try check("private and paused content excluded", imported == 0)
        let empty = board.clearContents()
        try check("unpublished revision is pending", !capture.captureChange())
        precondition(board.setString("A", forType: .string))
        try check("named pasteboard publishes under its existing revision", board.changeCount == empty)
        try check("same-revision content recovered", capture.captureChange() && imported == 1)
        let a = try top().id
        put("B"); precondition(capture.captureChange())
        let b = try top().id
        put("A"); precondition(capture.captureChange())
        let reopened = try HistoryStore(url: file, clock: { fixed })
        try check("fixed-clock A→B→A survives reopen with original IDs",
                  try reopened.search("", limit: 10, offset: 0).map(\.id) == [a,b,old])
        let oldTime = try store.search("旧别名", limit: 1, offset: 0)[0].copiedAt
        try store.setFavorite(id: old, favorite: false, name: "")
        try store.setFavorite(id: old, favorite: true, name: "换个别名")
        try check("changing favorites never moves the row",
                  try store.search("换个别名", limit: 1, offset: 0).first?.copiedAt == oldTime)
        try check("favorites-only filters independently", try store.search("", filter: .init(favoritesOnly: true), limit: 10, offset: 0).map(\.id) == [old])
        try check("old favorite remains searchable in all history", try store.search("旧收藏", limit: 1, offset: 0)[0].isFavorite)

        let rep = NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:2,pixelsHigh:2,bitsPerSample:8,samplesPerPixel:4,
                                   hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:8,bitsPerPixel:32)!
        let png = rep.representation(using:.png,properties:[:])!
        func putImage() {
            board.clearContents(); precondition(board.setData(png, forType: .png)); precondition(capture.captureChange())
        }
        let doc = dir.appendingPathComponent("合成.txt")
        try Data("fixture".utf8).write(to: doc)
        func putFiles() {
            let items = [doc, dir].map { url in
                let item = NSPasteboardItem(); item.setString(url.absoluteString, forType: .fileURL); return item
            }
            board.clearContents(); precondition(board.writeObjects(items)); precondition(capture.captureChange())
        }
        putImage(); let image = try top().id
        try store.saveRecognizedText("本地记录", id: image)
        try store.setFavorite(id: image, favorite: true, name: "样图")
        putFiles(); let files = try top().id
        putImage()
        try check("duplicate image moves with same bytes, alias, OCR and ID", try top().id == image && top().favoriteName == "样图" && store.recognizedText(id:image) == "本地记录")
        putFiles(); try check("duplicate multi-file group moves with original ID", try top().id == files)
        put("https://example.org/"); precondition(capture.captureChange()); let link = try top().id
        put("A"); precondition(capture.captureChange())
        var ownedWrites = 0
        func restore(_ id: Int64) throws {
            _ = try store.copy(id:id,writing:capture.copy,onHistoryError:{ _ in fatalError("recency write failed") })
            ownedWrites += 1
        }
        for id in [image,files,link,a] {
            let n = imported
            try restore(id); precondition(capture.captureChange())
            try check("own successful take moves same ID without recapture", try top().id == id && imported == n)
        }
        try FileManager.default.removeItem(at: doc)
        let rev = board.changeCount
        do { try restore(files); fatalError("missing file must fail") } catch ClipContentError.missingFiles { }
        try check("failed take preserves revision and order", try top().id == a && board.changeCount == rev)

        for n in 0..<120 { try store.record("旧记录 \(n)", at: fixed.addingTimeInterval(Double(-n-1))) }
        var chosen: Int64?
        panel = HistoryPanel(search:store.search, choose:{ clip in
            try! restore(clip.id); chosen = clip.id
        },delete:store.delete,setFavorite:store.setFavorite,getDays:{30},setDays:{_ in},
           loadContent:store.content,syncClipboard:capture.captureChange)
        defer { panel?.dismiss(); panel = nil }
        put("面板打开前最后一条"); panel!.show()
        let window = app.windows.first { $0.title == "拾贴" } as! HistoryWindow
        let root = window.contentView!
        root.layoutSubtreeIfNeeded()
        let table = children(root).compactMap { $0 as? NSTableView }.first!
        let query = children(root).compactMap { $0 as? NSSearchField }.first!
        func sorted() throws -> [Clip] { try store.search(query.stringValue, limit: 500, offset: 0) }
        try check("open flushes before 300 ms poll", try top().text == "面板打开前最后一条" && table.selectedRow == 0)
        let digit = NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:.command,timestamp:1,
                                     windowNumber:window.windowNumber,context:nil,characters:"1",charactersIgnoringModifiers:"1",
                                     isARepeat:false,keyCode:18)!
        put("快捷键前最新"); precondition(window.handleResultShortcut(digit,foreground:true,responder:query))
        try check("Cmd+1 synchronizes and chooses actual first row", try top().text == "快捷键前最新" && chosen == top().id)
        window.makeFirstResponder(query)
        let responder = window.firstResponder
        put("更新首行"); precondition(capture.captureChange())
        try check("head follows incoming copy without changing focus", try table.selectedRow == 0 && top().text == "更新首行" && window.firstResponder === responder)
        table.selectRowIndexes(IndexSet(integer: 3), byExtendingSelection: false)
        let selectedAtTop = try sorted()[3].id
        put("首屏浏览中"); precondition(capture.captureChange())
        try check("head viewport stays at top but an intentional older selection stays selected",
                  try sorted()[table.selectedRow].id == selectedAtTop && table.visibleRect.minY < 1)
        table.selectRowIndexes(IndexSet(integer: 79), byExtendingSelection: false); table.scrollRowToVisible(79)
        root.layoutSubtreeIfNeeded()
        let expected = try sorted()[79].id
        let viewportIndex = table.rows(in: table.visibleRect).location
        let viewportID = try sorted()[viewportIndex].id
        put("在旧记录处刷新"); precondition(capture.captureChange())
        try check("browsing retains last-page selection and viewport across insertion",
                  try sorted()[table.selectedRow].id == expected && sorted()[table.rows(in:table.visibleRect).location].id == viewportID)
        let firstIndex = table.rows(in:table.visibleRect).location
        let before = try sorted()
        let nextVisibleID = before[firstIndex + 1].id
        put(before[firstIndex].text); precondition(capture.captureChange())
        let anchorRow = table.rows(in:table.visibleRect).location
        try check("recopying the viewport anchor itself keeps neighboring text at reading depth",
                  try anchorRow > 20 && sorted()[anchorRow + 1].id == nextVisibleID && sorted()[table.selectedRow].id == expected)
        query.stringValue = "旧收藏"
        panel!.controlTextDidChange(.init(name:NSControl.textDidChangeNotification,object:query))
        put("不匹配"); precondition(capture.captureChange())
        try check("incoming copy never resets active search", query.stringValue == "旧收藏" && table.numberOfRows == 1)
        precondition(window.handleResultShortcut(digit,foreground:true,responder:query))
        try check("Cmd+1 honors matching results", chosen == old)
        try check("no errors on valid synthetic content", issues.isEmpty && ownedWrites == 6)
        print("Passed chronological history, favorites, deterministic duplicate ordering, native types, pending/paused/private reads, successful take, immediate open, shortcuts and stable browsing.")
    }
}
