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
    let searchText: String

    init(id: Int64, text: String, copiedAt: Date, isFavorite: Bool, favoriteName: String, kind: ClipKind = .text, searchText: String? = nil) {
        self.id = id
        self.text = text
        self.copiedAt = copiedAt
        self.isFavorite = isFavorite
        self.favoriteName = favoriteName
        self.kind = kind
        self.searchText = searchText ?? text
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

struct StorageUsage {
    let totalBytes: Int64
    let imageBytes: Int64
    let limitBytes: Int64
}

final class HistoryStore {
    private let clock: () -> Date
    private let url: URL
    private let database: OpaquePointer
    // A transaction holds the same lock across several statement helpers.
    private let lock = NSRecursiveLock()

    init(url: URL, clock: @escaping () -> Date = Date.init) throws {
        self.clock = clock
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
        // New databases return freed pages to the filesystem without a later rebuild.
        var fileInfo = stat()
        if fstat(file, &fileInfo) == 0 && fileInfo.st_size == 0 {
            try execute("PRAGMA auto_vacuum = FULL;")
        }
        try execute("BEGIN IMMEDIATE;")
        do {
            let version = try statement("PRAGMA user_version;") { stmt in
                let result = sqlite3_step(stmt)
                guard result == SQLITE_ROW else { throw HistoryError.storage(result) }
                return sqlite3_column_int(stmt, 0)
            }
            guard (0...4).contains(version) else { throw HistoryError.format }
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
            if version < 4 { try migrateToVersion4() }
            // Additive indexes also work with an existing v1.6 database. The older
            // favorite-prefixed indexes still serve the favorites-only views.
            try execute("""
                CREATE INDEX IF NOT EXISTS clips_recent ON clips(copied_at DESC,id DESC);
                CREATE INDEX IF NOT EXISTS clips_kind_recent ON clips(kind,copied_at DESC,id DESC);
                """)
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

    private func migrateToVersion4() throws {
        // The side table keeps OCR updates and quota scans away from the original image BLOBs.
        let contentSize = "length(CAST(text AS BLOB)) + length(CAST(favorite_name AS BLOB)) + COALESCE(length(payload),0)"
        try execute("""
            CREATE TABLE history_budget(id INTEGER PRIMARY KEY CHECK(id=1), total INTEGER NOT NULL DEFAULT 0,
                                        images INTEGER NOT NULL DEFAULT 0, max_bytes INTEGER NOT NULL DEFAULT 0);
            INSERT INTO history_budget(id) VALUES(1);
            CREATE TABLE clip_details(clip_id INTEGER PRIMARY KEY, content_bytes INTEGER NOT NULL,
                                      image_bytes INTEGER NOT NULL, ocr TEXT, ocr_bytes INTEGER NOT NULL DEFAULT 0);
            CREATE TRIGGER details_added AFTER INSERT ON clip_details BEGIN
                UPDATE history_budget SET total=total+NEW.content_bytes+NEW.ocr_bytes, images=images+NEW.image_bytes;
            END;
            CREATE TRIGGER details_removed AFTER DELETE ON clip_details BEGIN
                UPDATE history_budget SET total=total-OLD.content_bytes-OLD.ocr_bytes, images=images-OLD.image_bytes;
            END;
            CREATE TRIGGER details_resized AFTER UPDATE OF content_bytes,ocr_bytes ON clip_details BEGIN
                UPDATE history_budget SET total=total+NEW.content_bytes-OLD.content_bytes+NEW.ocr_bytes-OLD.ocr_bytes;
            END;
            INSERT INTO clip_details(clip_id,content_bytes,image_bytes)
                SELECT id, \(contentSize), CASE WHEN kind=2 THEN COALESCE(length(payload),0) ELSE 0 END FROM clips;
            CREATE TRIGGER clip_added AFTER INSERT ON clips BEGIN
                INSERT INTO clip_details(clip_id,content_bytes,image_bytes)
                    SELECT id, \(contentSize), CASE WHEN kind=2 THEN length(payload) ELSE 0 END FROM clips WHERE id=NEW.id;
            END;
            CREATE TRIGGER clip_named AFTER UPDATE OF favorite_name ON clips BEGIN
                UPDATE clip_details SET content_bytes=content_bytes+length(CAST(NEW.favorite_name AS BLOB))-length(CAST(OLD.favorite_name AS BLOB))
                    WHERE clip_id=NEW.id;
            END;
            CREATE TRIGGER clip_removed AFTER DELETE ON clips BEGIN
                DELETE FROM clip_details WHERE clip_id=OLD.id;
            END;
            CREATE INDEX images_waiting_for_ocr ON clip_details(clip_id DESC) WHERE image_bytes>0 AND ocr IS NULL;
            PRAGMA user_version=4;
            """)
    }

    func storageUsage() throws -> StorageUsage {
        try statement("SELECT total,images,max_bytes FROM history_budget WHERE id=1;") { stmt in
            guard sqlite3_step(stmt) == SQLITE_ROW else { throw HistoryError.format }
            return StorageUsage(totalBytes: sqlite3_column_int64(stmt,0), imageBytes: sqlite3_column_int64(stmt,1),
                                limitBytes: sqlite3_column_int64(stmt,2))
        }
    }

    func setStorageLimit(bytes: Int64) throws {
        guard bytes >= 0 else { throw HistoryError.format }
        try withinBudget {
            try statement("UPDATE history_budget SET max_bytes=? WHERE id=1;") { stmt in
                try check(sqlite3_bind_int64(stmt,1,bytes))
                try finish(stmt)
            }
        }
        // v1.5 and earlier used SQLite's default page recycling. Opting into a
        // budget is a convenient time to compact that file once. VACUUM is atomic;
        // if disk space is tight the logical quota still holds and pages are reused.
        if bytes > 0 {
            lock.lock()
            defer { lock.unlock() }
            let mode = try statement("PRAGMA auto_vacuum;") { stmt -> Int32 in
                guard sqlite3_step(stmt) == SQLITE_ROW else { throw HistoryError.format }
                return sqlite3_column_int(stmt, 0)
            }
            if mode == 0 {
                try? execute("PRAGMA auto_vacuum=FULL; VACUUM;")
            }
        }
    }

    private func withinBudget<T>(_ body: () throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        try execute("BEGIN IMMEDIATE;")
        do {
            let result = try body()
            let usage = try storageUsage()
            if usage.limitBytes > 0 && usage.totalBytes > usage.limitBytes {
                // Materialize the removal set before any DELETE triggers update the counters.
                try statement("""
                    WITH candidates AS MATERIALIZED (
                        SELECT id, COALESCE(SUM(d.content_bytes+d.ocr_bytes) OVER (
                            ORDER BY copied_at,id ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING),0) AS earlier_bytes
                        FROM clips JOIN clip_details d ON d.clip_id=id WHERE is_favorite=0
                    )
                    DELETE FROM clips WHERE id IN (SELECT id FROM candidates WHERE earlier_bytes < ?);
                    """) { stmt in
                    try check(sqlite3_bind_int64(stmt,1,usage.totalBytes - usage.limitBytes))
                    try finish(stmt)
                }
            }
            try execute("COMMIT;")
            return result
        } catch {
            try? execute("ROLLBACK;")
            throw error
        }
    }

    @discardableResult
    func record(_ content: ClipContent, at date: Date? = nil) throws -> Int64 {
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
        return try withinBudget {
            try statement("""
                INSERT INTO clips(text,copied_at,kind,media_hash,payload) VALUES(?,?,?,?,?)
                ON CONFLICT(kind,media_hash) WHERE kind >= 2
                  DO UPDATE SET copied_at = MAX(clips.copied_at,excluded.copied_at) RETURNING id;
                """) { stmt in
                try bind(label, to: stmt, at: 1)
                try check(sqlite3_bind_double(stmt, 2, try copyTime(date)))
                try check(sqlite3_bind_int(stmt, 3, kind.rawValue))
                try bind(hash, to: stmt, at: 4)
                try bind(bytes, to: stmt, at: 5)
                return try returnedID(stmt)
            }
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

    func content(id: Int64) throws -> ClipContent {
        let (text, kind) = try statement("SELECT text,kind FROM clips WHERE id=?;") { stmt -> (String, ClipKind) in
            try check(sqlite3_bind_int64(stmt,1,id))
            let step = sqlite3_step(stmt)
            if step == SQLITE_DONE { throw ClipContentError.missingRecord }
            guard step == SQLITE_ROW else { throw HistoryError.storage(step) }
            guard let kind = ClipKind(rawValue: sqlite3_column_int(stmt,1)) else { throw HistoryError.format }
            return (try readText(stmt, column: 0), kind)
        }
        if kind == .text || kind == .link { return .text(text) }
        return try mediaContent(id: id, kind: kind)
    }

    func content(for clip: Clip) throws -> ClipContent {
        if clip.kind == .text || clip.kind == .link { return .text(clip.text) }
        return try mediaContent(id: clip.id, kind: clip.kind)
    }

    private func mediaContent(id: Int64, kind: ClipKind) throws -> ClipContent {
        let bytes: Data = try statement("SELECT payload FROM clips WHERE id=? AND kind=?;") { stmt in
            try check(sqlite3_bind_int64(stmt, 1, id))
            try check(sqlite3_bind_int(stmt, 2, kind.rawValue))
            let result = sqlite3_step(stmt)
            if result == SQLITE_DONE { throw ClipContentError.missingRecord }
            guard result == SQLITE_ROW else { throw HistoryError.storage(result) }
            let size = Int(sqlite3_column_bytes(stmt, 0))
            guard (1...ClipImage.maximumBytes).contains(size),
                  let raw = sqlite3_column_blob(stmt, 0) else { throw HistoryError.format }
            return Data(bytes: raw, count: size)
        }
        if kind == .image { return .image(try ClipImage(data: bytes)) }
        let names = try JSONDecoder().decode([String].self, from: bytes)
        let urls = try names.map { name -> URL in
            guard let url = URL(string: name) else { throw ClipContentError.invalidFiles }
            return url
        }
        return .files(try ClipContent.validFiles(urls))
    }

    @discardableResult
    func record(_ text: String, at date: Date? = nil) throws -> Int64 {
        try withinBudget {
            try statement("""
                INSERT INTO clips(text, copied_at, kind) VALUES (?, ?, ?)
                ON CONFLICT(text) WHERE kind < 2 DO UPDATE SET copied_at = MAX(clips.copied_at, excluded.copied_at) RETURNING id;
                """) { stmt in
                try bind(text, to: stmt, at: 1)
                try check(sqlite3_bind_double(stmt, 2, try copyTime(date)))
                try check(sqlite3_bind_int(stmt, 3, ClipKind.isLink(text) ? 1 : 0))
                return try returnedID(stmt)
            }
        }
    }

    // Keep historical dates intact while ordering successive copies within the
    // same clock tick, even when a repeat keeps its older stable ID.
    private func copyTime(_ explicitDate: Date? = nil) throws -> Double {
        let now = (explicitDate ?? clock()).timeIntervalSince1970
        return try statement("SELECT copied_at FROM clips ORDER BY copied_at DESC,id DESC LIMIT 1;") { stmt in
            let result = sqlite3_step(stmt)
            if result == SQLITE_DONE { return now }
            guard result == SQLITE_ROW else { throw HistoryError.storage(result) }
            let latest = sqlite3_column_double(stmt, 0)
            return latest >= now && latest - now < 0.001 ? latest.nextUp : now
        }
    }

    // The system clipboard write is the success boundary. A database failure
    // after that must not turn a completed copy into a failed queue entry.
    func copy(id: Int64, writing write: (ClipContent) throws -> Int, onHistoryError: (Error) -> Void) throws -> Int {
        let revision = try write(content(id: id))
        do {
            try withinBudget {
                try statement("UPDATE clips SET copied_at=MAX(copied_at,?) WHERE id=?;") { stmt in
                    try check(sqlite3_bind_double(stmt, 1, try copyTime()))
                    try check(sqlite3_bind_int64(stmt, 2, id))
                    try finish(stmt)
                }
            }
        } catch { onHistoryError(error) }
        return revision
    }

    private func returnedID(_ stmt: OpaquePointer) throws -> Int64 {
        let step = sqlite3_step(stmt)
        guard step == SQLITE_ROW else { throw HistoryError.storage(step) }
        let id = sqlite3_column_int64(stmt,0)
        try finish(stmt)
        return id
    }

    func recognizedText(id: Int64) throws -> String? {
        try statement("SELECT ocr FROM clip_details WHERE clip_id=?;") { stmt in
            try check(sqlite3_bind_int64(stmt,1,id))
            let step = sqlite3_step(stmt)
            if step == SQLITE_DONE { return nil }
            guard step == SQLITE_ROW else { throw HistoryError.storage(step) }
            return sqlite3_column_type(stmt,0) == SQLITE_NULL ? nil : try readText(stmt,column:0)
        }
    }

    // An id upper bound permits a worker to pass a failed image and retry it in a later pass.
    func nextImageToIndex(before upperBound: Int64) throws -> Int64? {
        try statement("""
            SELECT clip_id FROM clip_details WHERE image_bytes>0 AND ocr IS NULL AND clip_id < ?
            ORDER BY clip_id DESC LIMIT 1;
            """) { stmt in
            try check(sqlite3_bind_int64(stmt,1,upperBound))
            let step = sqlite3_step(stmt)
            if step == SQLITE_DONE { return nil }
            guard step == SQLITE_ROW else { throw HistoryError.storage(step) }
            return sqlite3_column_int64(stmt,0)
        }
    }

    func saveRecognizedText(_ text: String, id: Int64) throws {
        try withinBudget {
            try statement("UPDATE clip_details SET ocr=?,ocr_bytes=? WHERE clip_id=? AND image_bytes>0 AND ocr IS NULL;") { stmt in
                try bind(text,to:stmt,at:1)
                try check(sqlite3_bind_int64(stmt,2,Int64(text.utf8.count)))
                try check(sqlite3_bind_int64(stmt,3,id))
                try finish(stmt)
            }
        }
    }

    func search(_ query: String, limit: Int, offset: Int) throws -> [Clip] {
        try search(query, filter: HistoryFilter(), limit: limit, offset: offset)
    }

    func search(_ query: String, filter: HistoryFilter, limit: Int, offset: Int) throws -> [Clip] {
        guard limit > 0 else { return [] }
        var conditions: [String] = []
        let hasTerms = query.contains { !$0.isWhitespace }
        let searchable = hasTerms ? "CASE WHEN d.ocr IS NULL OR d.ocr='' THEN text ELSE text || char(10) || d.ocr END" : "text"
        let from = hasTerms ? "clips JOIN clip_details d ON d.clip_id=clips.id" : "clips"
        if hasTerms { conditions.append("clip_matches(?3, \(searchable), favorite_name)") }
        if filter.start != nil { conditions.append("copied_at >= ?4") }
        if filter.end != nil { conditions.append("copied_at < ?5") }
        if filter.favoritesOnly { conditions.append("is_favorite = 1") }
        if filter.kind != .all { conditions.append("kind = ?6") }
        let whereClause = conditions.isEmpty ? "" : " WHERE " + conditions.joined(separator: " AND ")
        return try statement("""
            SELECT id, text, copied_at, is_favorite, favorite_name, kind, \(hasTerms ? searchable : "NULL") FROM \(from)\(whereClause)
            ORDER BY copied_at DESC, id DESC LIMIT ?1 OFFSET ?2;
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
                                  favoriteName: try readText(stmt, column: 4), kind: kind,
                                  searchText: hasTerms && kind == .image ? try readText(stmt,column:6) : nil))
            }
        }
    }

    func setFavorite(id: Int64, favorite: Bool, name: String) throws {
        try withinBudget {
            try statement("UPDATE clips SET is_favorite = ?, favorite_name = ? WHERE id = ?;") { stmt in
                try check(sqlite3_bind_int(stmt, 1, favorite ? 1 : 0))
                let alias = favorite ? name.trimmingCharacters(in: .whitespacesAndNewlines) : ""
                try bind(alias, to: stmt, at: 2)
                try check(sqlite3_bind_int64(stmt, 3, id))
                try finish(stmt)
            }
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
