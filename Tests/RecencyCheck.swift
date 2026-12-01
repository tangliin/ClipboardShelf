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
        try check("retaining a displaced selection never counts as a user-requested expansion",
                  !children(root).compactMap { $0 as? NSButton }.contains { $0.title == "收起" && !$0.isHiddenOrHasHiddenAncestor })
        query.stringValue = "旧收藏"
        panel!.controlTextDidChange(.init(name:NSControl.textDidChangeNotification,object:query))
        put("不匹配"); precondition(capture.captureChange())
        try check("incoming copy never resets active search", query.stringValue == "旧收藏" && table.numberOfRows == 1)
        precondition(window.handleResultShortcut(digit,foreground:true,responder:query))
        try check("Cmd+1 honors matching results", chosen == old)
        try check("no errors on valid synthetic content", issues.isEmpty && ownedWrites == 6)
        try verifyPaging(panel: panel!, window: window, table: table, query: query, store: store)
        print("Passed chronological history, favorites, deterministic duplicate ordering, native types, pending/paused/private reads, successful take, immediate open, shortcuts and stable browsing.")
    }

    static func verifyPaging(panel: HistoryPanel, window: HistoryWindow, table: NSTableView,
                             query: NSSearchField, store: HistoryStore) throws {
        for index in 0..<173 {
            let id = try store.record("分页样本 \(index)", at: Date())
            if index < 168 { try store.setFavorite(id: id, favorite: true, name: "") }
        }
        let root = window.contentView!
        let initialSize = window.frame.size
        window.setContentSize(NSSize(width: 540, height: 385))
        defer { window.setFrame(NSRect(origin: window.frame.origin, size: initialSize), display: true) }
        func setQuery(_ text: String) {
            query.stringValue = text
            panel.controlTextDidChange(.init(name: NSControl.textDidChangeNotification, object: query))
        }
        func click(_ control: NSControl) {
            precondition(!control.isHidden && control.isEnabled)
            precondition(NSApp.sendAction(control.action!, to: control.target, from: control))
            root.layoutSubtreeIfNeeded()
        }
        func visibleButton(_ title: String) -> NSButton? {
            children(root).compactMap { $0 as? NSButton }.first { $0.title == title && !$0.isHiddenOrHasHiddenAncestor }
        }
        func hitView(_ button: NSButton, offset: CGFloat = 0) -> NSView? {
            let point = NSPoint(x: button.bounds.midX + offset, y: button.bounds.midY)
            return root.hitTest(button.convert(point, to: root.superview))
        }
        func isClickable(_ button: NSButton, offset: CGFloat = 0) -> Bool {
            let hit = hitView(button, offset: offset)
            return hit === button || hit?.isDescendant(of: button) == true
        }
        let scope = children(root).compactMap { $0 as? NSSegmentedControl }.first!
        let menus = children(root).compactMap { $0 as? NSPopUpButton }
        let kind = menus.first { $0.itemTitles.contains("图片") }!
        let period = menus.first { $0.itemTitles.contains("今天") }!
        setQuery("分页样本")
        scope.selectedSegment = 1; click(scope)
        kind.selectItem(withTitle: "文本"); click(kind)
        period.selectItem(withTitle: "今天"); click(period)
        func filtersIntact() -> Bool {
            query.stringValue == "分页样本" && scope.selectedSegment == 1 &&
            kind.titleOfSelectedItem == "文本" && period.titleOfSelectedItem == "今天"
        }
        func atTop() -> Bool { table.visibleRect.minY <= 0.5 && table.selectedRow == 0 }
        try check("initial filtered page", filtersIntact() && table.numberOfRows == 80 && atTop())
        try check("initial top has no navigation clutter", visibleButton("收起") == nil && visibleButton("回到顶部") == nil)
        table.scrollRowToVisible(65)
        // The clip view posts its scroll and the stack reattaches the button on separate
        // layout passes on some AppKit versions, particularly on hosted displays.
        let deadline = Date().addingTimeInterval(2)
        repeat {
            root.layoutSubtreeIfNeeded()
            if let button = visibleButton("回到顶部"), button.bounds.width > 0,
               NSLocationInRange(65, table.rows(in: table.visibleRect)) { break }
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        } while Date() < deadline
        guard let top = visibleButton("回到顶部") else {
            fatalError("Return-to-top did not appear. Table visible rect: \(table.visibleRect), window: \(window.frame)")
        }
        let listFrame = table.enclosingScrollView!.convert(table.enclosingScrollView!.bounds, to: root)
        let arrowFrame = top.convert(top.bounds, to: root)
        // A 30pt alignment rect gives the legacy rounded button a 42pt frame, including
        // 6pt bezel insets on either side. On macOS 26 its frame and layout width match.
        let alignment = top.alignmentRect(forFrame: top.frame)
        let details = "alignment=\(alignment) frame=\(arrowFrame) insets=\(top.alignmentRectInsets) " +
            "list=\(listFrame) root=\(root.bounds) table=\(table.visibleRect) " +
            "AX=\(String(describing: top.accessibilityLabel())) tooltip=\(String(describing: top.toolTip))"
        try check("scroll did not reach the requested row. " + details, NSLocationInRange(65, table.rows(in: table.visibleRect)))
        try check("arrow needs its icon, accessible name and tooltip. " + details,
                  top.accessibilityLabel() == "回到顶部" && top.toolTip == "回到顶部并选中第一条记录" &&
                  top.image != nil && top.imagePosition == .imageOnly)
        try check("arrow layout or hit area is undersized. " + details,
                  (28...32).contains(alignment.width) && arrowFrame.width >= 28 && arrowFrame.height >= 18)
        try check("arrow must sit in the lower right outside the list. " + details,
                  root.bounds.contains(arrowFrame) && arrowFrame.maxY <= listFrame.minY && arrowFrame.midX > root.bounds.midX)
        for offset: CGFloat in [-13.5, 0, 13.5] {
            try check("arrow obstructed at x offset \(offset), hit=\(String(describing: hitView(top, offset: offset))). " + details,
                      isClickable(top, offset: offset))
        }
        click(top)
        try check("top on an unexpanded page selects first and keeps search and facets",
                  atTop() && table.numberOfRows == 80 && filtersIntact() && top.isHidden)
        click(visibleButton("显示更多")!)
        try check("first added item selected and visible",
                  table.numberOfRows == 160 && table.selectedRow == 80 &&
                  NSLocationInRange(80, table.rows(in: table.visibleRect)) && visibleButton("收起") != nil)
        for title in ["显示更多", "收起", "预览", "复制所选", "回到顶部"] {
            let control = visibleButton(title)
            try check("\(title) is hidden or obstructed at minimum width, frame=\(String(describing: control?.frame)). " + details,
                      control.map { isClickable($0) } == true)
        }
        click(top)
        try check("top preserves expanded rows and keyboard selection", table.numberOfRows == 160 &&
                  atTop() && filtersIntact() && window.firstResponder === table && visibleButton("收起") != nil)
        click(visibleButton("显示更多")!)
        try check("last page keeps collapse, hides more", table.numberOfRows == 168 && visibleButton("显示更多") == nil &&
                  table.selectedRow == 160 && !top.isHidden && visibleButton("收起") != nil)
        click(visibleButton("收起")!)
        try check("collapse restores exactly the first page and lists retain keyboard focus",
                  table.numberOfRows == 80 && atTop() && filtersIntact() && window.firstResponder === table &&
                  top.isHidden && visibleButton("收起") == nil && visibleButton("显示更多") != nil)
        click(visibleButton("显示更多")!)
        setQuery("没有这种分页样本")
        try check("new query resets pagination", table.numberOfRows == 0 && visibleButton("收起") == nil && top.isHidden)
        setQuery("分页样本")
        try check("new results start with first page", filtersIntact() && table.numberOfRows == 80 && atTop())
        print("Passed filtered pagination, end-of-results collapse, visible new rows, keyboard focus and unobstructed return-to-top.")
    }
}
