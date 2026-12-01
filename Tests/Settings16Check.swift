import AppKit

@main struct Settings16Check {
    static func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
    static func spin(_ seconds: Double = 0.15) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
    static func send(_ button: NSButton) { precondition(NSApp.sendAction(button.action!, to: button.target, from: button)) }
    static func main() throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
        app.appearance = NSAppearance(named: .aqua)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try HistoryStore(url: dir.appendingPathComponent("fixture.sqlite"))
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let capture = ClipboardCapture(pasteboard: board) { _ in fatalError("a restored image or OCR text was recaptured") }
        capture.start()
        defer { capture.stop() }
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 640, pixelsHigh: 480,
                                      bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false,
                                      colorSpaceName: .deviceRGB, bytesPerRow: 1920, bitsPerPixel: 24)!
        var seed: UInt32 = 11
        for i in 0..<(480*1920) {
            seed = 1664525 &* seed &+ 1013904223
            bitmap.bitmapData![i] = UInt8(seed >> 24)
        }
        let png = bitmap.representation(using: .png, properties: [:])!
        let imageID = try store.record(.image(ClipImage(data: png)), at: Date())
        let note = String(repeating: "读书会活动样本。", count: 14000)
        _ = try store.record(note, at: .distantPast)
        var days = 30
        let panel = HistoryPanel(search: store.search, choose: { clip in
            _ = try! capture.copy(store.content(for: clip))
        }, delete: store.delete, setFavorite: store.setFavorite, getDays: { days }, setDays: { days = $0 },
           loadContent: store.content, loadThumbnail: store.thumbnail)
        panel.configureAutoPaste(enabled: { false }, change: { _ in })
        panel.configureShortcut(current: { ShortcutChord.standard.label }, change: { _ in })
        panel.configureStorage(read: store.storageUsage, set: store.setStorageLimit)
        panel.configureRecognition(read: store.recognizedText, copy: { _ = try capture.copy(.text($0)) })
        let queue = PasteQueue()
        var menuAction: QueueAction?
        panel.configureQueue(queue, paused: { false }, shortcut: { ShortcutChord.standard.queueChord?.label }) {
            menuAction = $0
        }
        panel.show()
        defer { panel.dismiss() }
        spin()
        let parent = app.windows.first { $0.title == "拾贴" }!
        let root = parent.contentView!
        let controls = views(root)
        let queueMenu = controls.compactMap { $0 as? NSPopUpButton }.first { $0.pullsDown }!
        func selectQueueItem(_ prefix: String) {
            let item = queueMenu.menu!.items.dropFirst().first { $0.title.hasPrefix(prefix) }!
            precondition(NSApp.sendAction(item.action!, to: item.target, from: item))
        }
        selectQueueItem("开始收集"); precondition(menuAction == .start)
        queue.start(); queue.append(imageID); queue.append(imageID); panel.refreshQueue()
        selectQueueItem("结束并复制第一条"); precondition(menuAction == .finish)
        queue.finish(); panel.refreshQueue()
        precondition((parent as! HistoryWindow).copyNext != nil)
        (parent as! HistoryWindow).copyNext?(); precondition(menuAction == .next)
        selectQueueItem("取消连续粘贴"); precondition(menuAction == .cancel)
        queue.cancel(); panel.refreshQueue()
        precondition((parent as! HistoryWindow).copyNext == nil)
        let settings = controls.compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "settings" }!
        send(settings); spin(0.3)
        let sheet = parent.attachedSheet!
        let prefs = views(sheet.contentView!)
        let names = prefs.compactMap { ($0 as? NSTextField)?.stringValue }
        for label in ["历史与存储", "历史内容总量", "其中图片", "快捷键与粘贴", "图片文字识别"] {
            precondition(names.contains(label))
        }
        let limit = prefs.compactMap { $0 as? NSPopUpButton }.first { $0.itemTitles.contains("500 MiB") }!
        precondition(limit.titleOfSelectedItem == "不限" && limit.isEnabled)
        limit.selectItem(withTitle: "500 MiB")
        precondition(NSApp.sendAction(limit.action!, to: limit.target, from: limit))
        let deadline = Date().addingTimeInterval(4)
        while !limit.isEnabled && Date() < deadline { spin(0.04) }
        let usage = try store.storageUsage()
        precondition(usage.limitBytes == 500 << 20 && usage.imageBytes == png.count)
        if let path = CommandLine.arguments.dropFirst().first {
            // Reopen so the published screenshot shows the normal saved state without a transient notice.
            send(prefs.compactMap { $0 as? NSButton }.first { $0.title == "完成" }!)
            spin(0.25); send(settings); spin(0.35)
            let currentSheet = parent.attachedSheet!
            let done = views(currentSheet.contentView!).compactMap { $0 as? NSButton }.first { $0.title == "完成" }!
            currentSheet.makeFirstResponder(done)
            let view = currentSheet.contentView!
            view.layoutSubtreeIfNeeded()
            let out = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width * 2),
                                       pixelsHigh: Int(view.bounds.height * 2), bitsPerSample: 8, samplesPerPixel: 4,
                                       hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 32)!
            out.size = view.bounds.size
            view.cacheDisplay(in: view.bounds, to: out)
            try out.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path), options: .atomic)
        }
        var appliedAfterWarning = false
        panel.configureStorage(read: { StorageUsage(totalBytes: 600 << 20, imageBytes: 500 << 20, limitBytes: 500 << 20) },
                               set: { _ in appliedAfterWarning = true })
        limit.selectItem(withTitle: "100 MiB")
        precondition(NSApp.sendAction(limit.action!, to: limit.target, from: limit))
        spin(0.15)
        precondition(sheet.attachedSheet != nil && !appliedAfterWarning)
        sheet.endSheet(sheet.attachedSheet!, returnCode: .alertFirstButtonReturn)
        spin(0.2)
        precondition(!appliedAfterWarning && limit.titleOfSelectedItem == "500 MiB")
        panel.configureStorage(read: store.storageUsage, set: store.setStorageLimit)
        send(prefs.compactMap { $0 as? NSButton }.first { $0.title == "完成" }!); spin(0.25)
        send(controls.compactMap { $0 as? NSButton }.first { $0.title == "预览" }!); spin(0.2)
        let preview = parent.attachedSheet!
        let details = views(preview.contentView!)
        let copy = details.compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "copyRecognizedText" }!
        precondition(!copy.isEnabled)
        let recognized = "读书会活动\nBook Club 2026"
        try store.saveRecognizedText(recognized, id: imageID)
        panel.refresh(); spin()
        precondition(copy.isEnabled)
        precondition(details.compactMap { $0 as? NSTextView }.contains { $0.string == recognized })
        send(copy); capture.captureChange(); precondition(board.string(forType: .string) == recognized)
        send(details.compactMap { $0 as? NSButton }.first { $0.title == "关闭" }!); spin(0.3)
        let query = controls.compactMap { $0 as? NSSearchField }.first!
        query.stringValue = "2026 读书会"
        panel.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: query))
        let table = controls.compactMap { $0 as? NSTableView }.first!
        precondition(table.numberOfRows == 1)
        let row = table.view(atColumn: 0, row: 0, makeIfNecessary: true)!
        precondition(views(row).compactMap { $0 as? NSTextField }.contains { $0.stringValue.contains("2026") })
        send(controls.compactMap { $0 as? NSButton }.first { $0.title == "复制所选" }!)
        precondition(board.data(forType: .png) == png)
        print("Passed native grouped settings, byte totals, asynchronous quota, independent clipboard, live OCR preview copy, OCR match snippet and unchanged original.")
    }
}
