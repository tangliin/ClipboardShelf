import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import SQLite3

struct Clip {
    let id: Int64
    let text: String
    let copiedAt: Date
    let isFavorite: Bool
    let favoriteName: String
    let kind: ClipKind

    init(id: Int64, text: String, copiedAt: Date, isFavorite: Bool, favoriteName: String, kind: ClipKind = .text) {
        self.id = id
        self.text = text
        self.copiedAt = copiedAt
        self.isFavorite = isFavorite
        self.favoriteName = favoriteName
        self.kind = kind
    }
}

enum ClipKind: Int32 {
    case all = -1, text = 0, link = 1, image = 2, files = 3

    var symbol: String {
        switch self {
        case .image: return "photo"
        case .files: return "folder"
        case .link: return "link"
        default: return "doc.plaintext"
        }
    }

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
    private let url: URL
    private let database: OpaquePointer
    private let lock = NSLock()

    init(url: URL) throws {
        self.url = url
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
            guard (0...3).contains(version) else { throw HistoryError.format }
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
            if version < 3 { try migrateToVersion3() }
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

    private func migrateToVersion3() throws {
        // The old UNIQUE(text) would merge a file/image caption with unrelated text.
        // Preserve even previously allocated and deleted IDs across the table rebuild.
        try execute("""
            CREATE TABLE clips_v3 (
                id INTEGER PRIMARY KEY AUTOINCREMENT, text TEXT NOT NULL,
                copied_at REAL NOT NULL, is_favorite INTEGER NOT NULL DEFAULT 0,
                favorite_name TEXT NOT NULL DEFAULT '', kind INTEGER NOT NULL CHECK(kind BETWEEN 0 AND 3),
                media_hash BLOB, payload BLOB,
                CHECK((kind < 2 AND media_hash IS NULL AND payload IS NULL) OR
                      (kind >= 2 AND length(media_hash) = 32 AND payload IS NOT NULL))
            );
            INSERT INTO clips_v3(id,text,copied_at,is_favorite,favorite_name,kind)
                SELECT id,text,copied_at,is_favorite,favorite_name,is_link FROM clips;
            UPDATE sqlite_sequence SET seq = MAX(seq, COALESCE((SELECT seq FROM sqlite_sequence WHERE name='clips'),0))
                WHERE name='clips_v3';
            DROP TABLE clips;
            ALTER TABLE clips_v3 RENAME TO clips;
            CREATE UNIQUE INDEX clips_text_unique ON clips(text) WHERE kind < 2;
            CREATE UNIQUE INDEX clips_media_unique ON clips(kind,media_hash) WHERE kind >= 2;
            CREATE INDEX clips_by_favorite_date ON clips(is_favorite DESC,copied_at DESC,id DESC);
            CREATE INDEX clips_by_type_favorite_date ON clips(kind,is_favorite DESC,copied_at DESC,id DESC);
            PRAGMA user_version = 3;
            """)
    }

    func record(_ content: ClipContent, at date: Date) throws {
        let label: String
        let kind: ClipKind
        let bytes: Data
        switch content {
        case .text(let text): return try record(text, at: date)
        case .image(let image):
            label = image.label
            kind = .image
            bytes = image.data
        case .files(let urls):
            let files = try ClipContent.validFiles(urls)
            label = ClipContent.fileLabel(files)
            kind = .files
            bytes = try JSONEncoder().encode(files.map(\.absoluteString))
            guard bytes.count <= ClipImage.maximumBytes else { throw ClipContentError.invalidFiles }
        }
        let hash = Data(SHA256.hash(data: bytes))
        try statement("""
            INSERT INTO clips(text,copied_at,kind,media_hash,payload) VALUES(?,?,?,?,?)
            ON CONFLICT(kind,media_hash) WHERE kind >= 2
              DO UPDATE SET copied_at = MAX(clips.copied_at,excluded.copied_at);
            """) { stmt in
            try bind(label, to: stmt, at: 1)
            try check(sqlite3_bind_double(stmt, 2, date.timeIntervalSince1970))
            try check(sqlite3_bind_int(stmt, 3, kind.rawValue))
            try bind(hash, to: stmt, at: 4)
            try bind(bytes, to: stmt, at: 5)
            try finish(stmt)
        }
    }

    // A thumbnail read owns a short-lived read-only SQLite handle; it never holds
    // the main history connection's lock while reading a BLOB or decoding an image.
    func thumbnail(id: Int64) -> CGImage? {
        func readImageData() -> Data? {
            var db: OpaquePointer?
            let result = sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil)
            defer { sqlite3_close(db) }
            guard result == SQLITE_OK, let db else { return nil }
            sqlite3_busy_timeout(db, 500)
            var stmt: OpaquePointer?
            let query = "SELECT payload FROM clips WHERE id=? AND kind=2 AND length(payload) BETWEEN 1 AND ?;"
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK,
                  sqlite3_bind_int64(stmt, 1, id) == SQLITE_OK,
                  sqlite3_bind_int(stmt, 2, Int32(ClipImage.maximumBytes)) == SQLITE_OK,
                  sqlite3_step(stmt) == SQLITE_ROW,
                  let bytes = sqlite3_column_blob(stmt, 0) else { return nil }
            return Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 0)))
        }
        return readImageData().flatMap(ClipImage.rowThumbnail)
    }

    func content(for clip: Clip) throws -> ClipContent {
        if clip.kind == .text || clip.kind == .link { return .text(clip.text) }
        let bytes: Data = try statement("SELECT payload FROM clips WHERE id=? AND kind=?;") { stmt in
            try check(sqlite3_bind_int64(stmt, 1, clip.id))
            try check(sqlite3_bind_int(stmt, 2, clip.kind.rawValue))
            let result = sqlite3_step(stmt)
            if result == SQLITE_DONE { throw ClipContentError.missingRecord }
            guard result == SQLITE_ROW else { throw HistoryError.storage(result) }
            let size = Int(sqlite3_column_bytes(stmt, 0))
            guard (1...ClipImage.maximumBytes).contains(size),
                  let raw = sqlite3_column_blob(stmt, 0) else { throw HistoryError.format }
            return Data(bytes: raw, count: size)
        }
        if clip.kind == .image { return .image(try ClipImage(data: bytes)) }
        let names = try JSONDecoder().decode([String].self, from: bytes)
        let urls = try names.map { name -> URL in
            guard let url = URL(string: name) else { throw ClipContentError.invalidFiles }
            return url
        }
        return .files(try ClipContent.validFiles(urls))
    }

    func record(_ text: String, at date: Date) throws {
        try statement("""
            INSERT INTO clips(text, copied_at, kind) VALUES (?, ?, ?)
            ON CONFLICT(text) WHERE kind < 2 DO UPDATE SET copied_at = MAX(clips.copied_at, excluded.copied_at);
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
        if filter.kind != .all { conditions.append("kind = ?6") }
        let whereClause = conditions.isEmpty ? "" : " WHERE " + conditions.joined(separator: " AND ")
        return try statement("""
            SELECT id, text, copied_at, is_favorite, favorite_name, kind FROM clips\(whereClause)
            ORDER BY is_favorite DESC, copied_at DESC, id DESC LIMIT ?1 OFFSET ?2;
            """) { stmt in
            try check(sqlite3_bind_int64(stmt, 1, Int64(limit)))
            try check(sqlite3_bind_int64(stmt, 2, Int64(max(offset, 0))))
            if hasTerms { try bind(query, to: stmt, at: 3) }
            if let start = filter.start { try check(sqlite3_bind_double(stmt, 4, start.timeIntervalSince1970)) }
            if let end = filter.end { try check(sqlite3_bind_double(stmt, 5, end.timeIntervalSince1970)) }
            if filter.kind != .all { try check(sqlite3_bind_int(stmt, 6, filter.kind.rawValue)) }
            var clips: [Clip] = []
            while true {
                let result = sqlite3_step(stmt)
                if result == SQLITE_DONE { return clips }
                guard result == SQLITE_ROW else { throw HistoryError.storage(result) }
                guard let kind = ClipKind(rawValue: sqlite3_column_int(stmt, 5)), kind != .all else { throw HistoryError.format }
                clips.append(Clip(id: sqlite3_column_int64(stmt, 0),
                                  text: try readText(stmt, column: 1),
                                  copiedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 2)),
                                  isFavorite: sqlite3_column_int(stmt, 3) != 0,
                                  favoriteName: try readText(stmt, column: 4), kind: kind))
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

    private func bind(_ data: Data, to stmt: OpaquePointer, at index: Int32) throws {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        try data.withUnsafeBytes { bytes in
            try check(sqlite3_bind_blob64(stmt, index, bytes.baseAddress, UInt64(bytes.count), transient))
        }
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
