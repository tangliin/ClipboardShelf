import Foundation
import SQLite3

@main
struct Store12Check {
    static func expect(_ message: String, _ condition: @autoclosure () throws -> Bool) throws {
        if try !condition() { fatalError(message) }
    }

    static func withDB(_ url: URL, _ body: (OpaquePointer) throws -> Void) throws {
        var db: OpaquePointer?
        precondition(sqlite3_open(url.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        try body(db!)
    }

    static func createV1(_ url: URL) throws {
        try withDB(url) { db in
            precondition(sqlite3_exec(db, """
                CREATE TABLE clips(id INTEGER PRIMARY KEY AUTOINCREMENT, text TEXT NOT NULL UNIQUE, copied_at REAL NOT NULL);
                CREATE INDEX clips_by_date ON clips(copied_at DESC, id DESC);
                INSERT INTO clips(id,text,copied_at) VALUES
                    (7,'中文手册',1000),(8,'HTTPS://example.org/资料',1100),
                    (9,'一段文字 https://example.org',1200),(10,'www.example.cn/index',1300);
                PRAGMA user_version=1;
                """, nil, nil, nil) == SQLITE_OK)
        }
    }

    static func main() throws {
        let fileManager = FileManager.default
        let directory = fileManager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? fileManager.removeItem(at: directory) }
        let file = directory.appendingPathComponent("v1.sqlite")
        try createV1(file)
        func time(_ value: Double) -> Date { Date(timeIntervalSince1970: value) }
        do {
            let store = try HistoryStore(url: file)
            let migrated = try store.search("", limit: 20, offset: 0)
            try expect("Old IDs, order and flags", migrated.map(\.id) == [10,9,8,7] &&
                       migrated.allSatisfy { !$0.isFavorite && $0.favoriteName.isEmpty })
            try expect("Old URLs classified", try store.search("", filter: .init(kind: .link), limit: 10, offset: 0).map(\.id) == [10,8])
            try store.setFavorite(id: 8, favorite: true, name: "  参考 Link_%  ")
            try store.setFavorite(id: 7, favorite: true, name: "")
            try store.record("HTTPS://example.org/资料", at: time(1400))
            try store.record("https://swift.org/", at: time(1410))
            try store.record("适用新版", at: time(1410))
            try store.record("https://", at: time(1500))
            try store.record("https://swift.org/a b", at: time(1501))
            try store.record("https://example.org/新资料", at: time(1502))
        }

        let store = try HistoryStore(url: file)
        let all = try store.search("", limit: 100, offset: 0)
        let favorite = all.first { $0.id == 8 }
        try expect("Dedup, ID and alias survived reopening", all.count == 9 &&
                   favorite?.favoriteName == "参考 Link_%" && favorite?.text == "HTTPS://example.org/资料" &&
                   favorite?.isFavorite == true && favorite?.copiedAt == time(1400))
        try expect("All history sorts by copy time, including favorites",
                   all.first?.copiedAt == time(1502) && all.last?.id == 7 &&
                   all.map(\.copiedAt) == all.map(\.copiedAt).sorted(by: >))
        try expect("Case-insensitive literal alias search",
                   try store.search("lInK_%", limit: 10, offset: 0).map(\.id) == [8])
        try expect("Unordered terms can span alias and original text",
                   try store.search("资料　\t Link_%\nEXAMPLE.org", limit: 5, offset: 0).map(\.id) == [8])
        try expect("Every search term is required", try store.search("参考 missing", limit: 20, offset: 0).isEmpty)
        try expect("Whitespace alone preserves chronological ordering",
                   try store.search("　 \t\n", limit: 100, offset: 0).map(\.id) == all.map(\.id))
        try expect("Quotes and punctuation are literal", try store.search("资料 '", limit: 20, offset: 0).isEmpty)
        try expect("Events in the same clock tick retain copy order",
                   all.filter { (1410..<1410.001).contains($0.copiedAt.timeIntervalSince1970) }.map(\.text) == ["适用新版","https://swift.org/"])
        let combined = HistoryFilter(start: time(1400), end: time(1410), favoritesOnly: true, kind: .link)
        try expect("Intersect date, keyword, favorite and kind",
                   try store.search("参考 example", filter: combined, limit: 1, offset: 0).map(\.id) == [8])
        let range = HistoryFilter(start: time(1300), end: time(1502), kind: .link)
        try expect("Filter before paginating", try store.search("", filter: range, limit: 1, offset: 2).map(\.id) == [10])
        try expect("Exclusive end excludes later link",
                   try store.search("新资料", filter: range, limit: 10, offset: 0).isEmpty)
        let plain = try store.search("", filter: .init(kind: .text), limit: 100, offset: 0).map(\.text)
        try expect("Malformed URLs and prose count as text",
                   plain.contains("https://") && plain.contains("https://swift.org/a b") &&
                   plain.contains("一段文字 https://example.org"))
        try store.prune(before: time(1410))
        try expect("Favorites ignore expiry", try store.search("", filter: .init(favoritesOnly: true), limit: 10, offset: 0).map(\.id) == [8,7])
        try store.setFavorite(id: 8, favorite: true, name: "更新名称")
        try expect("Rename replaces old alias", try store.search("参考", limit: 10, offset: 0).isEmpty)
        try store.setFavorite(id: 8, favorite: false, name: "不应保留")
        try expect("Unfavorite clears alias", try store.search("HTTPS://example.org/资料", limit: 1, offset: 0).first?.favoriteName == "")
        try store.prune(before: time(1410))
        try expect("Removed favorite eligible for pruning", try store.search("HTTPS://example.org/资料", limit: 1, offset: 0).isEmpty)

        // Inject a schema conflict midway through migration. Removing it must permit a clean retry.
        let retryFile = directory.appendingPathComponent("retry.sqlite")
        try createV1(retryFile)
        try withDB(retryFile) { db in
            precondition(sqlite3_exec(db, "CREATE INDEX clips_by_type_favorite_date ON clips(id);", nil, nil, nil) == SQLITE_OK)
        }
        try expect("Migration reports failure", (try? HistoryStore(url: retryFile)) == nil)
        try withDB(retryFile) { db in
            precondition(sqlite3_exec(db, "DROP INDEX clips_by_type_favorite_date;", nil, nil, nil) == SQLITE_OK)
        }
        let restored = try HistoryStore(url: retryFile)
        try expect("Retry after rollback preserves rows", try restored.search("", limit: 10, offset: 0).map(\.id) == [10,9,8,7])
        let original = "Mémo\u{0}😀 ÉTÉ\r\n第二行"
        try restored.record(original, at: time(1600))
        let unicode = try restored.search("第二行\nété\tMémo\u{0}😀", limit: 5, offset: 0)
        try expect("Unicode case matching across NUL/newline preserves original", unicode.map(\.text) == [original])
        print("Passed SQLite v1 migration, rollback/retry, type and date filters, favorites, alias search, deduplication, ordering, pagination, and retention.")
    }
}
