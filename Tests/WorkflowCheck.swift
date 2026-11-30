import AppKit

@main
struct WorkflowCheck {
    static func main() throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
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
        var chosen: String?
        let panel = HistoryPanel(search: restored.search, choose: { clip in
            precondition(capture.copy(clip.text) != nil)
            chosen = clip.text
        }, delete: restored.delete, setFavorite: restored.setFavorite, getDays: { 30 }, setDays: { _ in })
        panel.show()
        defer { panel.dismiss() }
        guard let root = app.windows.first(where: { $0.title == "拾贴" })?.contentView else {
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
        print("Passed capture, persistence, panel search, Return, clipboard restore and 30-day expiry.")
    }
}
