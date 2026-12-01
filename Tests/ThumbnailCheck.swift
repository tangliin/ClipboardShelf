import AppKit
import SQLite3

@main
struct ThumbnailCheck {
    static func syntheticPNG(width: Int, height: Int, red: CGFloat) -> Data {
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.clear(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setFillColor(red: red, green: 0.6, blue: 0.5, alpha: 1)
        ctx.fill(CGRect(x: width/4, y: height/4, width: width/2, height: height/2))
        return NSBitmapImageRep(cgImage: ctx.makeImage()!).representation(using: .png, properties: [:])!
    }

    static func wait(_ message: String, until: () -> Bool) {
        let deadline = Date().addingTimeInterval(3)
        while !until() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.012)) }
        precondition(until(), message)
    }

    static func seed15(_ url: URL, _ landscape: Data, _ portrait: Data) {
        var db: OpaquePointer?
        precondition(sqlite3_open(url.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        precondition(sqlite3_exec(db, """
            PRAGMA user_version=3;
            CREATE TABLE clips(id INTEGER PRIMARY KEY AUTOINCREMENT,text TEXT NOT NULL,copied_at REAL NOT NULL,
                is_favorite INTEGER NOT NULL DEFAULT 0,favorite_name TEXT NOT NULL DEFAULT '',
                kind INTEGER NOT NULL,media_hash BLOB,payload BLOB);
            """, nil, nil, nil) == SQLITE_OK)
        // Raw v1.5 rows, including a bad image and a file group. Even image-shaped bytes
        // in a file row must never become a thumbnail or cause any file to be opened.
        for (index, pair) in [(2, landscape), (2, portrait), (2, Data([1,2,3])), (3, landscape)].enumerated() {
            var stmt: OpaquePointer?
            precondition(sqlite3_prepare_v2(db, "INSERT INTO clips(id,text,copied_at,kind,payload) VALUES(?, '已收藏', 3, ?, ?)", -1, &stmt, nil) == SQLITE_OK)
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, Int64(index + 1))
            sqlite3_bind_int(stmt, 2, Int32(pair.0))
            let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            pair.1.withUnsafeBytes { raw in
                precondition(sqlite3_bind_blob(stmt, 3, raw.baseAddress, Int32(raw.count), copy) == SQLITE_OK)
            }
            precondition(sqlite3_step(stmt) == SQLITE_DONE)
        }
    }

    static func main() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("v15.sqlite")
        let wide = syntheticPNG(width: 1600, height: 800, red: 0.8)
        let tall = syntheticPNG(width: 400, height: 1200, red: 0.2)
        seed15(file, wide, tall)
        let store = try HistoryStore(url: file)
        let first = store.thumbnail(id: 1)!
        precondition(first.width == 128 && first.height == 64)
        let bitmap = NSBitmapImageRep(cgImage: first)
        precondition(bitmap.colorAt(x: 0, y: 0)!.alphaComponent == 0)
        precondition(bitmap.colorAt(x: 64, y: 32)!.alphaComponent > 0.98)
        precondition(store.thumbnail(id: 3) == nil && store.thumbnail(id: 4) == nil && store.thumbnail(id: 40) == nil)
        let rect = NSRect(x: 0, y: 0, width: 64, height: 38)
        let fit = ShelfImageTile.fitted(NSSize(width: 1600, height: 800), inside: rect)
        precondition(fit == NSRect(x: 0, y: 3, width: 64, height: 32))

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 520, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let cell = HistoryResultView(frame: NSRect(x: 0, y: 20, width: 520, height: 48))
        window.contentView!.addSubview(cell)
        let gate = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var starts = [Int64: Int]()
        func count(_ id: Int64) -> Int { lock.lock(); defer { lock.unlock() }; return starts[id, default: 0] }
        let thumbnails = HistoryThumbnails { id in
            precondition(!Thread.isMainThread)
            lock.lock(); starts[id, default: 0] += 1; lock.unlock()
            if id == 1 { precondition(gate.wait(timeout: .now()+3) == .success) }
            return store.thumbnail(id: id)
        }
        let row = SearchTerms("").row(text: "图片 · PNG", alias: "")
        func display(_ id: Int64?, favorite: Bool = false) {
            cell.display(row, favorite: favorite, date: "今天", number: 1, symbol: "photo",
                         imageID: id, thumbnails: thumbnails)
            cell.viewWillDraw()
        }
        display(1)
        precondition(count(1) == 0, "A hidden window must not load its images")
        window.orderFront(nil)
        cell.viewWillDraw()
        wait("visible row started") { count(1) == 1 }
        display(2, favorite: true)
        wait("portrait replaces wide request") { cell.imageTile.picture != nil }
        let size = cell.imageTile.picture!.size
        precondition(size.height == 128 && size.width < 45 && !cell.imageTile.isHidden && cell.imageTile.favorite)
        gate.signal()
        RunLoop.main.run(until: Date().addingTimeInterval(0.12))
        precondition(cell.imageTile.picture?.size == size, "cancelled result must not replace a reused cell")
        display(nil)
        precondition(cell.imageTile.isHidden && cell.imageTile.picture == nil)
        display(2)
        precondition(cell.imageTile.picture?.size == size && count(2) == 1 && !cell.imageTile.favorite)
        display(3, favorite: true)
        wait("corrupt request started") { count(3) == 1 }
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        precondition(!cell.imageTile.isHidden && cell.imageTile.favorite && cell.imageTile.picture == nil)
        cell.prepareForReuse()
        precondition(cell.imageTile.picture == nil)
        window.orderOut(nil)
        let original = try store.search("", filter: .init(kind: .image), limit: 10, offset: 0).first { $0.id == 1 }!
        guard case .image(let image) = try store.content(for: original) else { fatalError("original image missing") }
        precondition(image.data == wide && image.width == 1600 && image.height == 800)
        print("Passed v1.5 row, alpha, aspect fit, native downsampling, visible-only background loading, cache, reuse, favorite badge, safe fallback and unchanged original.")
    }
}
