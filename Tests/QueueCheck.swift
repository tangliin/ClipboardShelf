import AppKit

@main struct QueueCheck {
    static func main() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let queue = PasteQueue()
        var history: [Int64: ClipContent] = [:]
        let capture = ClipboardCapture(pasteboard: board, onIssue: { _ in preconditionFailure() }) { item in
            let id = Int64(history.count+1); history[id] = item; queue.append(id)
        }
        func put(_ text: String, privateCopy: Bool = false) {
            let item = NSPasteboardItem()
            item.setString(text, forType: .string)
            if privateCopy { item.setString("", forType: .init("org.nspasteboard.ConcealedType")) }
            board.clearContents(); precondition(board.writeObjects([item]))
        }
        capture.start()
        defer { capture.stop() }
        put("before session"); capture.captureChange()
        queue.start()
        put("A"); capture.captureChange()
        put("private", privateCopy: true); capture.captureChange()
        put("A"); capture.captureChange()
        put("B"); capture.captureChange()
        queue.finish()
        precondition(queue.count == 3 && queue.phase == .ready && queue.position == 0)
        func take() throws {
            _ = try queue.take { id in _ = try capture.copy(history[id]!) }
        }
        try take(); precondition(board.string(forType: .string) == "A" && queue.position == 1)
        capture.captureChange()
        put("outside collection"); capture.captureChange()
        precondition(queue.position == 1 && queue.count == 3)
        try take(); precondition(board.string(forType: .string) == "A")
        let revision = board.changeCount
        do {
            _ = try queue.take { _ in
                _ = try capture.copy(.files([FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)]))
            }
            preconditionFailure("missing file must fail")
        } catch ClipContentError.missingFiles { }
        precondition(queue.position == 2 && queue.failed && board.changeCount == revision)
        try take(); precondition(queue.phase == .idle && board.string(forType: .string) == "B")
        queue.start(); queue.append(4); queue.append(4); queue.finish()
        let didTake = try queue.take { _ in
            precondition(!((try? queue.take { _ in fatalError("reentrant write") }) ?? true))
            _ = try capture.copy(.text("own duplicate"))
        }
        precondition(didTake && queue.position == 1 && queue.count == 2)
        do { _ = try queue.take { _ in throw ClipContentError.missingRecord } } catch {}
        queue.skipFailed(); precondition(queue.phase == .idle)
        queue.start(); queue.append(3); queue.cancel()
        precondition(queue.count == 0 && queue.phase == .idle && board.string(forType: .string) == "own duplicate")
        queue.start(); queue.finish()
        precondition(queue.phase == .idle)
        print("Passed ordered duplicates, named pasteboard, privacy, session boundary, explicit advance, failed-write retry/skip, reentrancy, cancellation and unchanged clipboard.")
    }
}
