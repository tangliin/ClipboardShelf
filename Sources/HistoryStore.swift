import Darwin
import Foundation
import SQLite3

struct Clip {
    let id: Int64
    let text: String
    let copiedAt: Date
    let isFavorite: Bool
    let favoriteName: String
}

enum ClipKind {
    case all, text, link

    // Recognize a whole web address. Prose containing a URL remains a text clip.
    fileprivate static func isLink(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = trimmed.prefix(8).lowercased()
        let address: String
        if prefix.hasPrefix("https://") || prefix.hasPrefix("http://") {
            address = trimmed
        } else if prefix.hasPrefix("www.") {
            address = "https://" + trimmed
        } else {
            return false
        }
        guard trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              trimmed.rangeOfCharacter(from: .controlCharacters) == nil,
              let host = URLComponents(string: address)?.host, !host.isEmpty else { return false }
        return prefix.hasPrefix("www.") ? host.count > 4 : true
    }
}

struct HistoryFilter {
    var start: Date? = nil
    var end: Date? = nil  // Exclusive, so adjacent calendar ranges never overlap.
    var favoritesOnly: Bool = false
    var kind: ClipKind = .all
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
        try registerSearchMatcher()
        try execute("PRAGMA secure_delete = ON;")
        try execute("BEGIN IMMEDIATE;")
        do {
            let version = try statement("PRAGMA user_version;") { stmt in
                let result = sqlite3_step(stmt)
                guard result == SQLITE_ROW else { throw HistoryError.storage(result) }
                return sqlite3_column_int(stmt, 0)
            }
            guard (0...2).contains(version) else { throw HistoryError.format }
            if version == 0 {
                try execute("""
                    CREATE TABLE IF NOT EXISTS clips (
                        id INTEGER PRIMARY KEY AUTOINCREMENT,
                        text TEXT NOT NULL UNIQUE,
                        copied_at REAL NOT NULL
                    );
                    """)
            }
            if version < 2 { try migrateToVersion2() }
            try execute("COMMIT;")
        } catch {
            try? execute("ROLLBACK;")
            throw error
        }
    }

    deinit { sqlite3_close(database) }

    private func registerSearchMatcher() throws {
        // SQLite owns the parsed query for the lifetime of this bound argument; it can
        // discard the cache at any time. No query or item data is interpolated into SQL.
        try check(sqlite3_create_function_v2(database, "clip_matches", 3, SQLITE_UTF8 | SQLITE_DETERMINISTIC,
                                              nil, { context, _, args in
            guard let context, let args,
                  let text = HistoryStore.searchValue(args[1]),
                  let alias = HistoryStore.searchValue(args[2]) else {
                sqlite3_result_error_nomem(context)
                return
            }
            let terms: SearchTerms
            if let cached = sqlite3_get_auxdata(context, 0) {
                terms = Unmanaged<SearchTerms>.fromOpaque(cached).takeUnretainedValue()
            } else {
                guard let query = HistoryStore.searchValue(args[0]) else {
                    sqlite3_result_error_nomem(context)
                    return
                }
                terms = SearchTerms(query as String)
                sqlite3_set_auxdata(context, 0, Unmanaged.passRetained(terms).toOpaque()) { pointer in
                    if let pointer { Unmanaged<SearchTerms>.fromOpaque(pointer).release() }
                }
            }
            sqlite3_result_int(context, terms.matches(text: text, alias: alias) ? 1 : 0)
        }, nil, nil, nil))
    }

    private static func searchValue(_ value: OpaquePointer?) -> NSString? {
        guard let bytes = sqlite3_value_text(value) else { return nil }
        let buffer = UnsafeBufferPointer(start: bytes, count: Int(sqlite3_value_bytes(value)))
        return String(decoding: buffer, as: UTF8.self) as NSString
    }

    private func migrateToVersion2() throws {
        // Classify old rows inside SQLite without loading the entire history into memory.
        let status = sqlite3_create_function_v2(database, "clip_is_link", 1, SQLITE_UTF8, nil, { context, _, values in
            guard let value = values?[0], let bytes = sqlite3_value_text(value) else {
                sqlite3_result_error_nomem(context)
                return
            }
            let text = String(decoding: UnsafeBufferPointer(start: bytes, count: Int(sqlite3_value_bytes(value))),
                              as: UTF8.self)
            sqlite3_result_int(context, ClipKind.isLink(text) ? 1 : 0)
        }, nil, nil, nil)
        try check(status)
        try execute("""
            ALTER TABLE clips ADD COLUMN is_favorite INTEGER NOT NULL DEFAULT 0;
            ALTER TABLE clips ADD COLUMN favorite_name TEXT NOT NULL DEFAULT '';
            ALTER TABLE clips ADD COLUMN is_link INTEGER NOT NULL DEFAULT 0;
            UPDATE clips SET is_link = clip_is_link(text);
            CREATE INDEX clips_by_favorite_date ON clips(is_favorite DESC, copied_at DESC, id DESC);
            CREATE INDEX clips_by_type_favorite_date ON clips(is_link, is_favorite DESC, copied_at DESC, id DESC);
            DROP INDEX IF EXISTS clips_by_date;
            PRAGMA user_version = 2;
            """)
    }

    func record(_ text: String, at date: Date) throws {
        try statement("""
            INSERT INTO clips(text, copied_at, is_link) VALUES (?, ?, ?)
            ON CONFLICT(text) DO UPDATE SET copied_at = MAX(clips.copied_at, excluded.copied_at);
            """) { stmt in
            try bind(text, to: stmt, at: 1)
            try check(sqlite3_bind_double(stmt, 2, date.timeIntervalSince1970))
            try check(sqlite3_bind_int(stmt, 3, ClipKind.isLink(text) ? 1 : 0))
            try finish(stmt)
        }
    }

    func search(_ query: String, limit: Int, offset: Int) throws -> [Clip] {
        try search(query, filter: HistoryFilter(), limit: limit, offset: offset)
    }

    func search(_ query: String, filter: HistoryFilter, limit: Int, offset: Int) throws -> [Clip] {
        guard limit > 0 else { return [] }
        var conditions: [String] = []
        let hasTerms = query.contains { !$0.isWhitespace }
        if hasTerms { conditions.append("clip_matches(?3, text, favorite_name)") }
        if filter.start != nil { conditions.append("copied_at >= ?4") }
        if filter.end != nil { conditions.append("copied_at < ?5") }
        if filter.favoritesOnly { conditions.append("is_favorite = 1") }
        switch filter.kind {
        case .all: break
        case .text: conditions.append("is_link = 0")
        case .link: conditions.append("is_link = 1")
        }
        let whereClause = conditions.isEmpty ? "" : " WHERE " + conditions.joined(separator: " AND ")
        return try statement("""
            SELECT id, text, copied_at, is_favorite, favorite_name FROM clips\(whereClause)
            ORDER BY is_favorite DESC, copied_at DESC, id DESC LIMIT ?1 OFFSET ?2;
            """) { stmt in
            try check(sqlite3_bind_int64(stmt, 1, Int64(limit)))
            try check(sqlite3_bind_int64(stmt, 2, Int64(max(offset, 0))))
            if hasTerms { try bind(query, to: stmt, at: 3) }
            if let start = filter.start { try check(sqlite3_bind_double(stmt, 4, start.timeIntervalSince1970)) }
            if let end = filter.end { try check(sqlite3_bind_double(stmt, 5, end.timeIntervalSince1970)) }
            var clips: [Clip] = []
            while true {
                let result = sqlite3_step(stmt)
                if result == SQLITE_DONE { return clips }
                guard result == SQLITE_ROW else { throw HistoryError.storage(result) }
                clips.append(Clip(id: sqlite3_column_int64(stmt, 0),
                                  text: try readText(stmt, column: 1),
                                  copiedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 2)),
                                  isFavorite: sqlite3_column_int(stmt, 3) != 0,
                                  favoriteName: try readText(stmt, column: 4)))
            }
        }
    }

    func setFavorite(id: Int64, favorite: Bool, name: String) throws {
        try statement("UPDATE clips SET is_favorite = ?, favorite_name = ? WHERE id = ?;") { stmt in
            try check(sqlite3_bind_int(stmt, 1, favorite ? 1 : 0))
            let alias = favorite ? name.trimmingCharacters(in: .whitespacesAndNewlines) : ""
            try bind(alias, to: stmt, at: 2)
            try check(sqlite3_bind_int64(stmt, 3, id))
            try finish(stmt)
        }
    }

    func prune(before cutoff: Date) throws {
        try statement("DELETE FROM clips WHERE is_favorite = 0 AND copied_at < ?;") { stmt in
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

    private func readText(_ stmt: OpaquePointer, column: Int32) throws -> String {
        guard let bytes = sqlite3_column_text(stmt, column) else { throw HistoryError.storage(SQLITE_NOMEM) }
        return String(decoding: UnsafeBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(stmt, column))),
                      as: UTF8.self)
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
