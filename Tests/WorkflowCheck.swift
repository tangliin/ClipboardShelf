import AppKit

@main
struct WorkflowCheck {
    static func main() throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let db = directory.appendingPathComponent("history.sqlite")
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let store = try HistoryStore(url: db)
        let capture = ClipboardCapture(pasteboard: board) { text in
            try! store.record(text, at: Date())
        }
        capture.start()
        defer { capture.stop() }

        board.clearContents()
        board.setString("资料 Example.org/README", forType: .string)
        RunLoop.main.run(until: Date().addingTimeInterval(0.8))
        let now = Date()
        try store.record("刚好满三十天", at: now.addingTimeInterval(-30 * 86400))
        try store.record("已经过期", at: now.addingTimeInterval(-31 * 86400))
        try store.prune(before: now.addingTimeInterval(-30 * 86400))
        let restored = try HistoryStore(url: db)
        let remaining = try restored.search("", limit: 10, offset: 0)
        precondition(remaining.map(\.text) == ["资料 Example.org/README", "刚好满三十天"])
        for needle in ["资料", "readme", "Example.org"] {
            let hits = try restored.search(needle, limit: 10, offset: 0)
            precondition(hits.count == 1)
        }

        board.clearContents()
        board.setString("第二条", forType: .string)
        RunLoop.main.run(until: Date().addingTimeInterval(0.8))
        for index in 1...11 {
            try restored.record("列表样本 \(index)\n正文末尾的 Jade 文本", at: now.addingTimeInterval(Double(index)))
        }
        try restored.record("无关正文", at: now.addingTimeInterval(30))
        let aliasClip = try restored.search("列表样本 6", limit: 1, offset: 0)[0]
        try restored.setFavorite(id: aliasClip.id, favorite: true, name: "Jade 收藏")
        var chosen: String?
        var days = 30
        var paste = false
        let panel = HistoryPanel(search: restored.search, choose: { clip in
            _ = try! capture.copy(restored.content(for: clip))
            chosen = clip.text
        }, delete: restored.delete, setFavorite: restored.setFavorite, getDays: { days }, setDays: { days = $0 },
           loadContent: restored.content, loadThumbnail: restored.thumbnail)
        panel.configureShortcut(current: { "⌃`" }, change: { _ in })
        panel.configureAutoPaste(enabled: { paste }, change: { paste = $0 })
        panel.show()
        defer { panel.dismiss() }
        guard let window = app.windows.first(where: { $0.title == "拾贴" }) as? HistoryWindow, let root = window.contentView else {
            preconditionFailure("Panel not found")
        }
        func allViews(_ view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap(allViews)
        }
        let views = allViews(root)
        let query = views.compactMap { $0 as? NSSearchField }.first!
        query.stringValue = "readme"
        panel.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: query))
        let table = views.compactMap { $0 as? NSTableView }.first!
        precondition(table.numberOfRows == 1)
        let handled = panel.control(query, textView: NSTextView(), doCommandBy: #selector(NSResponder.insertNewline(_:)))
        precondition(handled && chosen == "资料 Example.org/README" && board.string(forType: .string) == chosen)
        func settle(_ seconds: Double = 0.12) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
        func key(_ digit: String, flags: NSEvent.ModifierFlags = .command, repeatKey: Bool = false) -> NSEvent {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 1,
                             windowNumber: window.windowNumber, context: nil, characters: digit,
                             charactersIgnoringModifiers: digit, isARepeat: repeatKey, keyCode: 18)!
        }
        func send(_ button: NSButton) { _ = NSApp.sendAction(button.action!, to: button.target, from: button) }
        query.stringValue = "jade"
        panel.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: query))
        settle()
        precondition(table.numberOfRows == 11)
        let results = try restored.search("jade", limit: 11, offset: 0)
        let cell = table.view(atColumn: 0, row: 0, makeIfNecessary: true)!
        let labels = allViews(cell).compactMap { $0 as? NSTextField }
        precondition(labels.contains { $0.stringValue == "⌘1" })
        let favoriteRow = results.firstIndex { $0.id == aliasClip.id }!
        let favoriteCell = table.view(atColumn: 0, row: favoriteRow, makeIfNecessary: true)!
        let name = allViews(favoriteCell).compactMap { $0 as? NSTextField }.first { $0.stringValue == "Jade 收藏" }!
        precondition(name.attributedStringValue.attribute(.backgroundColor, at: 0, effectiveRange: nil) != nil)
        precondition(!allViews(root).contains { ($0 as? NSButton)?.title == "更改快捷键" })

        // Use events scoped to this panel. No global shortcuts or synthetic cross-app input.
        // Command-line runners may have no active WindowServer session. Drive the same routing
        // code with explicit foreground state and an isolated AppKit field editor.
        let editor = NSTextView()
        func route(_ event: NSEvent, foreground: Bool = true) -> Bool {
            window.handleResultShortcut(event, foreground: foreground, responder: editor)
        }
        precondition(!route(key("9"), foreground: false))
        if window.isKeyWindow && app.isActive {
            window.makeFirstResponder(query)
            precondition(window.performKeyEquivalent(with: key("2")) && chosen == results[1].text)
        }
        precondition(route(key("9")) && chosen == results[8].text)
        let ninth = chosen
        _ = route(key("1", flags: [.command, .shift]))
        _ = route(key("1", repeatKey: true))
        precondition(chosen == ninth)
        editor.setMarkedText("拼", selectedRange: NSRange(location: 1, length: 0),
                             replacementRange: NSRange(location: NSNotFound, length: 0))
        precondition(editor.hasMarkedText() && !route(key("1")) && chosen == ninth)
        editor.unmarkText()
        query.stringValue = "jade"
        panel.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: query))
        window.makeFirstResponder(table)
        precondition(route(key("1")) && chosen == results[0].text)
        precondition(chosen != "Jade 收藏" && board.string(forType: .string) == chosen)

        // The settings sheet owns all three preferences. While it is open a result cannot be selected by shortcut.
        send(views.compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "settings" }!)
        settle(0.3)
        let sheet = window.attachedSheet!
        let controls = allViews(sheet.contentView!)
        let buttons = controls.compactMap { $0 as? NSButton }
        let daysField = controls.compactMap { $0 as? NSTextField }.first { $0.isEditable }!
        daysField.stringValue = "45"
        send(buttons.first { $0.title == "应用" }!)
        precondition(days == 45)
        daysField.stringValue = "15"
        send(buttons.first { $0.title == "应用" }!)
        settle(0.2)
        precondition(sheet.attachedSheet != nil && days == 45)
        sheet.endSheet(sheet.attachedSheet!, returnCode: .alertFirstButtonReturn)
        settle(0.2)
        precondition(daysField.stringValue == "45" && days == 45)
        let toggle = buttons.first { $0.title == "取用后粘贴到原输入框" }!
        toggle.state = .on
        send(toggle)
        precondition(paste)
        let old = chosen
        _ = route(key("2"))
        precondition(chosen == old)
        send(buttons.first { $0.title == "更改快捷键" }!)
        settle(0.3)
        precondition(sheet.attachedSheet != nil, "Shortcut recorder should be attached to settings")
        sheet.endSheet(sheet.attachedSheet!, returnCode: .cancel)
        settle(0.2)
        send(buttons.first { $0.title == "完成" }!)
        settle(0.25)
        precondition(window.attachedSheet == nil)
        // Drive the visible type filter, native media previews and result shortcut through the panel.
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1280, pixelsHigh: 720, bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 32)!
        let png = rep.representation(using: .png, properties: [:])!
        try restored.record(.image(ClipImage(data: png)), at: now)
        let syntheticFiles = [db, directory]
        try restored.record(.files(syntheticFiles), at: now)
        query.stringValue = ""
        panel.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: query))
        let kind = views.compactMap { $0 as? NSPopUpButton }.first { $0.itemTitles.contains("图片") }!
        let previewButton = views.compactMap { $0 as? NSButton }.first { $0.title == "预览" }!
        for isImage in [true, false] {
            kind.selectItem(withTitle: isImage ? "图片" : "文件")
            send(kind)
            settle()
            precondition(table.numberOfRows == 1)
            // A virtual display may not schedule a paint for the window. Lay out the
            // real table, retain no cell across run-loop turns, and drive its drawing hook.
            table.scrollRowToVisible(0)
            root.layoutSubtreeIfNeeded()
            func currentCell() -> HistoryResultView? {
                table.rowView(atRow: 0, makeIfNecessary: true)?.layoutSubtreeIfNeeded()
                return table.view(atColumn: 0, row: 0, makeIfNecessary: true) as? HistoryResultView
            }
            if isImage {
                let deadline = Date().addingTimeInterval(6)
                var visiblePicture = false
                repeat {
                    if let cell = currentCell(), cell.window === window, !cell.visibleRect.isEmpty {
                        cell.viewWillDraw()
                        visiblePicture = !cell.imageTile.isHidden && cell.imageTile.picture != nil
                    }
                    if !visiblePicture { settle(0.02) }
                } while !visiblePicture && Date() < deadline
                let cell = currentCell()
                precondition(visiblePicture,
                             "Filtered image row did not show its thumbnail. window=\(window.isVisible), attached=\(cell?.window === window), cell=\(String(describing: cell?.visibleRect)), table=\(table.visibleRect), hidden=\(String(describing: cell?.imageTile.isHidden))")
            } else {
                guard let cell = currentCell() else { preconditionFailure("File row did not materialize") }
                precondition(cell.imageTile.isHidden && cell.imageTile.picture == nil)
            }
            precondition(views.compactMap { $0 as? NSButton }.contains { $0.title == "复制所选" && $0.isEnabled })
            window.makeFirstResponder(table)
            if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 1,
                                            windowNumber: window.windowNumber, context: nil, characters: " ",
                                            charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49) {
                table.keyDown(with: event)
            } else { preconditionFailure("could not construct preview key") }
            settle(0.25)
            let preview = window.attachedSheet!
            if isImage {
                precondition(preview.frame.width <= window.frame.width && preview.frame.height <= window.frame.height)
                precondition(allViews(preview.contentView!).compactMap { $0 as? NSImageView }.contains { $0.image?.isValid == true })
            } else {
                let text = allViews(preview.contentView!).compactMap { $0 as? NSTextView }.first!.string
                precondition(syntheticFiles.allSatisfy { text.contains($0.path) })
            }
            send(allViews(preview.contentView!).compactMap { $0 as? NSButton }.first { $0.title == "关闭" }!)
            settle(0.25)
            precondition(window.attachedSheet == nil && previewButton.isEnabled && route(key("1")))
            if isImage { precondition(board.data(forType: .png) == png) }
            else { precondition(board.pasteboardItems?.compactMap { $0.string(forType: .fileURL) } == syntheticFiles.map(\.absoluteString)) }
        }
        print("Passed isolated history, highlights, scoped ⌘1–9, IME guard, settings and nested shortcut recording.")
    }
}
