import Darwin
import Foundation
import SQLite3

struct Clip {
    let id: Int64
    let text: String
    let copiedAt: Date
}

private enum HistoryError: LocalizedError {
    case storage(Int32)
    case format

    var errorDescription: String? {
        switch self {
        case .storage(let code): return "无法读写剪贴板数据库（SQLite \(code)）。"
        case .format: return "剪贴板数据库格式不受支持。"
        }
    }
}

final class HistoryStore {
    private let database: OpaquePointer
    private let lock = NSLock()

    init(url: URL) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        // SQLite inherits the database mode for temporary journal files.
        let file = Darwin.open(url.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { Darwin.close(file) }
        guard fchmod(file, 0o600) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

        var handle: OpaquePointer?
        let status = sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil)
        guard status == SQLITE_OK, let handle else {
            sqlite3_close(handle)
            throw HistoryError.storage(status)
        }
        database = handle
        sqlite3_busy_timeout(handle, 5000)
        try execute("PRAGMA secure_delete = ON;")
        try execute("BEGIN IMMEDIATE;")
        do {
            try statement("PRAGMA user_version;") { stmt in
                let result = sqlite3_step(stmt)
                guard result == SQLITE_ROW else { throw HistoryError.storage(result) }
                guard (0...1).contains(sqlite3_column_int(stmt, 0)) else { throw HistoryError.format }
            }
            try execute("""
                CREATE TABLE IF NOT EXISTS clips (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    text TEXT NOT NULL UNIQUE,
                    copied_at REAL NOT NULL
                );
                CREATE INDEX IF NOT EXISTS clips_by_date ON clips(copied_at DESC, id DESC);
                PRAGMA user_version = 1;
                COMMIT;
                """)
        } catch {
            try? execute("ROLLBACK;")
            throw error
        }
    }

    deinit { sqlite3_close(database) }

    func record(_ text: String, at date: Date) throws {
        try statement("""
            INSERT INTO clips(text, copied_at) VALUES (?, ?)
            ON CONFLICT(text) DO UPDATE SET copied_at = MAX(clips.copied_at, excluded.copied_at);
            """) { stmt in
            try bind(text, to: stmt, at: 1)
            try check(sqlite3_bind_double(stmt, 2, date.timeIntervalSince1970))
            try finish(stmt)
        }
    }

    func search(_ query: String, limit: Int, offset: Int) throws -> [Clip] {
        guard limit > 0 else { return [] }
        let filter = query.isEmpty ? "" : "WHERE instr(lower(text), lower(?3)) > 0"
        return try statement("""
            SELECT id, text, copied_at FROM clips \(filter)
            ORDER BY copied_at DESC, id DESC LIMIT ?1 OFFSET ?2;
            """) { stmt in
            try check(sqlite3_bind_int64(stmt, 1, Int64(limit)))
            try check(sqlite3_bind_int64(stmt, 2, Int64(max(offset, 0))))
            if !query.isEmpty { try bind(query, to: stmt, at: 3) }
            var clips: [Clip] = []
            while true {
                let result = sqlite3_step(stmt)
                if result == SQLITE_DONE { return clips }
                guard result == SQLITE_ROW else { throw HistoryError.storage(result) }
                guard let bytes = sqlite3_column_text(stmt, 1) else { throw HistoryError.storage(SQLITE_NOMEM) }
                let length = Int(sqlite3_column_bytes(stmt, 1))
                let text = String(decoding: UnsafeBufferPointer(start: bytes, count: length), as: UTF8.self)
                clips.append(Clip(id: sqlite3_column_int64(stmt, 0), text: text,
                                  copiedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 2))))
            }
        }
    }

    func prune(before cutoff: Date) throws {
        try statement("DELETE FROM clips WHERE copied_at < ?;") { stmt in
            try check(sqlite3_bind_double(stmt, 1, cutoff.timeIntervalSince1970))
            try finish(stmt)
        }
    }

    func delete(id: Int64) throws {
        try statement("DELETE FROM clips WHERE id = ?;") { stmt in
            try check(sqlite3_bind_int64(stmt, 1, id))
            try finish(stmt)
        }
    }

    private func statement<T>(_ sql: String, _ perform: (OpaquePointer) throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        var stmt: OpaquePointer?
        try check(sqlite3_prepare_v2(database, sql, -1, &stmt, nil))
        guard let stmt else { throw HistoryError.format }
        defer { sqlite3_finalize(stmt) }
        return try perform(stmt)
    }

    private func bind(_ text: String, to stmt: OpaquePointer, at index: Int32) throws {
        let copyBytes = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        let size = UInt64(text.utf8.count)
        try text.withCString { bytes in
            try check(sqlite3_bind_text64(stmt, index, bytes, size, copyBytes, UInt8(SQLITE_UTF8)))
        }
    }

    private func finish(_ stmt: OpaquePointer) throws {
        let result = sqlite3_step(stmt)
        guard result == SQLITE_DONE else { throw HistoryError.storage(result) }
    }

    private func execute(_ sql: String) throws {
        try check(sqlite3_exec(database, sql, nil, nil, nil))
    }

    private func check(_ status: Int32) throws {
        guard status == SQLITE_OK else { throw HistoryError.storage(status) }
    }
}
