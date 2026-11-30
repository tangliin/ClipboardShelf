import AppKit

// Exercises the real macOS pasteboard server without touching the user's general clipboard.
@main
struct CaptureCheck {
    static func main() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var received: [String] = []
        let capture = ClipboardCapture(pasteboard: board) { received.append($0) }
        defer { capture.stop() }

        func put(_ pairs: [(NSPasteboard.PasteboardType, String)]) {
            let item = NSPasteboardItem()
            for (type, value) in pairs { precondition(item.setString(value, forType: type)) }
            board.clearContents()
            precondition(board.writeObjects([item]))
        }
        func poll() { RunLoop.main.run(until: Date().addingTimeInterval(0.65)) }

        put([(.string, "Before launch")])
        capture.start()
        capture.start()
        poll()
        precondition(received.isEmpty)
        put([(.string, "中文 text")])
        poll()
        precondition(received == ["中文 text"])
        put([(.URL, "https://example.org/")])
        poll()
        precondition(received.last == "https://example.org/" && received.count == 2)
        put([(.string, "Dummy"), (.init("org.nspasteboard.ConcealedType"), "")])
        poll()
        put([(.string, "Dummy file name"), (.fileURL, "file:///sample")])
        poll()
        put([(.string, "Dummy alt text"), (.png, "placeholder")])
        poll()
        let restoredRevision = capture.copy("Previously saved")
        precondition(restoredRevision == board.changeCount)
        poll()
        precondition(received.count == 2)
        capture.stop()
        put([(.string, "While paused")])
        capture.start()
        poll()
        precondition(received.count == 2)
        put([(.string, "After resuming")])
        poll()
        precondition(received.last == "After resuming" && received.count == 3)
        print("CaptureCheck passed")
    }
}
