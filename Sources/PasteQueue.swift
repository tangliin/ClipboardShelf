import Foundation

enum QueueAction: Int { case start, finish, next, skip, cancel }
enum QueuePhase { case idle, collecting, ready }

// Store only IDs. Repeated copies of the same history item are distinct queue entries.
final class PasteQueue {
    private(set) var phase = QueuePhase.idle
    private var entries: [Int64] = []
    private(set) var position = 0
    private(set) var failed = false
    private var writing = false
    private var generation = UUID()
    var count: Int { entries.count }

    var progress: String {
        switch phase {
        case .idle: return "连续粘贴"
        case .collecting: return "收集中 · \(count) 条"
        case .ready: return "待取用 · \(position + 1)/\(count)"
        }
    }

    func start() {
        guard phase == .idle else { return }
        generation = UUID()
        phase = .collecting
    }

    func append(_ id: Int64) {
        if phase == .collecting { entries.append(id) }
    }

    func finish() {
        guard phase == .collecting else { return }
        if entries.isEmpty { cancel() } else { phase = .ready }
    }

    @discardableResult
    func take(_ write: (Int64) throws -> Void) throws -> Bool {
        guard phase == .ready, !writing else { return false }
        let session = generation
        writing = true
        defer { writing = false }
        do { try write(entries[position]) }
        catch {
            if generation == session { failed = true }
            throw error
        }
        guard generation == session else { return false }
        advance()
        return true
    }

    func skipFailed() {
        if phase == .ready && failed && !writing { advance() }
    }

    private func advance() {
        failed = false
        position += 1
        if position == entries.count { cancel() }
    }

    func cancel() {
        generation = UUID()
        entries.removeAll(keepingCapacity: false)
        position = 0
        failed = false
        phase = .idle
    }

    func actions(paused: Bool) -> [(String, QueueAction, Bool)] {
        switch phase {
        case .idle: return [("开始收集", .start, !paused)]
        case .collecting: return [(count == 0 ? "结束收集" : "结束并复制第一条（共 \(count) 条）", .finish, true), ("取消收集", .cancel, true)]
        case .ready:
            var options: [(String, QueueAction, Bool)] = [("复制下一条（\(position + 1)/\(count)）", .next, true)]
            if failed { options.append(("跳过这一条", .skip, true)) }
            options.append(("取消连续粘贴", .cancel, true))
            return options
        }
    }
}
