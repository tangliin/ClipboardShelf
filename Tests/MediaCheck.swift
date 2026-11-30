import AppKit
import ImageIO
import SQLite3
import UniformTypeIdentifiers

@main
enum MediaCheck {
    static func expect(_ message: String, _ predicate: @autoclosure () throws -> Bool) throws {
        if try !predicate() { fatalError(message) }
    }

    static func png(_ blue: UInt8 = 0) -> Data {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 1,
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 8, bitsPerPixel: 32)!
        let pixels: [UInt8] = [0, 0, 0, 0, 120, 30, blue, 160]
        for (i, b) in pixels.enumerated() { rep.bitmapData![i] = b }
        return rep.representation(using: .png, properties: [:])!
    }

    static func checkNativeImageReceivers(_ capture: ClipboardCapture, _ board: NSPasteboard, sample: Data) throws {
        _ = NSApplication.shared
        let cg = NSBitmapImageRep(data: sample)!.cgImage!
        for type in ClipImage.supported {
            let encoded = NSMutableData()
            let destination = CGImageDestinationCreateWithData(encoded, type.identifier as CFString, 1, nil)!
            CGImageDestinationAddImage(destination, cg, nil)
            precondition(CGImageDestinationFinalize(destination))
            let image = try ClipImage(data: encoded as Data)
            _ = try capture.copy(.image(image))
            try expect("original image representation round-trip: \(type)", image.type == type &&
                       board.data(forType: .init(type.identifier)) == encoded as Data)
            let receiver = NSTextView()
            receiver.isRichText = true
            receiver.importsGraphics = true
            try expect("native AppKit image paste: \(type)", NSImage(pasteboard: board)?.isValid == true &&
                       receiver.readSelection(from: board) && receiver.textStorage?.containsAttachments == true)
        }
    }

    static func withDB<T>(_ url: URL, _ perform: (OpaquePointer) -> T) -> T {
        var handle: OpaquePointer?
        precondition(sqlite3_open(url.path, &handle) == SQLITE_OK)
        defer { sqlite3_close(handle) }
        return perform(handle!)
    }

    static func exec(_ db: OpaquePointer, _ sql: String) {
        precondition(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
    }

    static func number(_ db: OpaquePointer, _ sql: String) -> Int64 {
        var stmt: OpaquePointer?
        precondition(sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK)
        defer { sqlite3_finalize(stmt) }
        precondition(sqlite3_step(stmt) == SQLITE_ROW)
        return sqlite3_column_int64(stmt, 0)
    }

    static func main() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = dir.appendingPathComponent("media.sqlite")
        withDB(db) { handle in
            exec(handle, """
                CREATE TABLE clips(id INTEGER PRIMARY KEY AUTOINCREMENT,text TEXT NOT NULL UNIQUE,copied_at REAL NOT NULL,
                    is_favorite INTEGER NOT NULL DEFAULT 0,favorite_name TEXT NOT NULL DEFAULT '',is_link INTEGER NOT NULL DEFAULT 0);
                INSERT INTO clips VALUES(4,'https://example.test/',17,1,'旧链接',1);
                INSERT INTO clips(id,text,copied_at) VALUES(92,'deleted',0);
                DELETE FROM clips WHERE id=92;
                PRAGMA user_version=2;
                CREATE TABLE injected(col); CREATE INDEX clips_media_unique ON injected(col);
                """)
        }
        try expect("v2 migration failure propagates", (try? HistoryStore(url: db)) == nil)
        withDB(db) { handle in
            precondition(number(handle, "PRAGMA user_version;") == 2)
            precondition(number(handle, "SELECT count(*) FROM clips WHERE id=4 AND is_link=1 AND is_favorite=1 AND favorite_name='旧链接';") == 1)
            exec(handle, "DROP TABLE injected;")
        }
        var store = try HistoryStore(url: db)
        let legacy = try store.search("", limit: 5, offset: 0)
        try expect("v2 existing IDs, kinds, favorite alias, timestamp preserved",
                   legacy.count == 1 && legacy[0].id == 4 && legacy[0].kind == .link &&
                   legacy[0].isFavorite && legacy[0].favoriteName == "旧链接" && legacy[0].copiedAt.timeIntervalSince1970 == 17)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var recorded = 0
        var issues: [Error] = []
        let stamp = Date(timeIntervalSince1970: 300)
        let capture = ClipboardCapture(pasteboard: board, onIssue: { issues.append($0) }) {
            do { try store.record($0, at: stamp); recorded += 1 }
            catch { fatalError(error.localizedDescription) }
        }
        capture.start()
        defer { capture.stop() }
        func write(_ items: [NSPasteboardItem]) {
            board.clearContents()
            precondition(board.writeObjects(items))
            capture.captureChange()
        }

        let original = png()
        func imageItem() -> NSPasteboardItem {
            let item = NSPasteboardItem()
            precondition(item.setData(original, forType: .png))
            precondition(item.setString("do not store alt", forType: .string))
            return item
        }
        func fileItem(_ url: URL) -> NSPasteboardItem {
            let item = NSPasteboardItem()
            precondition(item.setString(url.absoluteString, forType: .fileURL))
            return item
        }
        func stringItem(_ type: NSPasteboard.PasteboardType, _ value: String) -> NSPasteboardItem {
            let item = NSPasteboardItem()
            precondition(item.setString(value, forType: type))
            return item
        }
        let doc = dir.appendingPathComponent("合成 发票.txt", isDirectory: false)
        let folder = dir.appendingPathComponent("样本目录", isDirectory: true)
        try Data("not imported by clipboard history".utf8).write(to: doc)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let files = [doc, folder]
        write([imageItem(), stringItem(.init("org.nspasteboard.ConcealedType"), "")])
        write([fileItem(doc), stringItem(.init("org.nspasteboard.TransientType"), "")])
        write([stringItem(.init("local.clipboardshelf.restored"), "foreign-session"), imageItem()])
        try expect("private marker wins across items before payload processing", recorded == 0 && issues.isEmpty)
        write([imageItem()])
        write([fileItem(doc), fileItem(folder)])
        try expect("one native image and one ordered group of file refs", recorded == 2 && issues.isEmpty)
        let img = try store.search("图片 PNG", filter: .init(kind: .image), limit: 20, offset: 0).first!
        let refs = try store.search("发票 目录", filter: .init(kind: .files), limit: 20, offset: 0).first!
        try expect("IDs never reused after migration", img.id > 92)
        try expect("images and files not represented by alternate strings", try store.search("do not store", limit: 20, offset: 0).isEmpty)
        try expect("file contents not imported", try store.search("imported", limit: 20, offset: 0).isEmpty)
        try store.setFavorite(id: img.id, favorite: true, name: "透明样片")
        try store.setFavorite(id: refs.id, favorite: true, name: "一套附件")
        write([imageItem()])
        write([fileItem(doc), fileItem(folder)])
        store = try HistoryStore(url: db)
        let favorites = try store.search("", filter: .init(favoritesOnly: true), limit: 20, offset: 0)
        try expect("reopen + same bytes/path order preserves ID and aliases", favorites.map(\.id) == [refs.id, img.id, 4])
        try expect("image alias plus label search", try store.search("透明 png", limit: 2, offset: 0).map(\.id) == [img.id])
        let imageContent = try store.content(for: img)
        guard case .image(let image) = imageContent else { fatalError("image expected") }
        try expect("original RGBA PNG retained", image.data == original && image.width == 2 && image.height == 1 && image.type == .png)
        let revision = try capture.copy(imageContent)
        try expect("native pasteboard image, dimensions and alpha", board.changeCount == revision &&
                   board.data(forType: .png) == original &&
                   NSBitmapImageRep(data: board.data(forType: .png)!)!.colorAt(x: 0, y: 0)!.alphaComponent == 0)
        try expect("image preview decodes", try image.previewImage().isValid)
        capture.captureChange()
        let fileContent = try store.content(for: refs)
        guard case .files(let restored) = fileContent else { fatalError("files expected") }
        try expect("preserve Unicode names, directory URLs and order", restored.map(\.absoluteString) == files.map(\.absoluteString))
        _ = try capture.copy(fileContent)
        let nativeFiles = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        try expect("native NSURL reader gets original two paths", nativeFiles?.map(\.path) == files.map(\.path))
        capture.captureChange()
        try expect("own restored objects ignored", recorded == 4)
        try FileManager.default.removeItem(at: doc)
        _ = capture.copy("untouched sentinel")
        let unchanged = board.changeCount
        do { _ = try capture.copy(fileContent); fatalError("missing files must be rejected") }
        catch ClipContentError.missingFiles(let missing) { precondition(missing == [doc]) }
        try expect("missing reference leaves original revision and contents", board.changeCount == unchanged && board.string(forType: .string) == "untouched sentinel")
        write([stringItem(.png, "not an image")])
        try expect("malformed declared image gives a meaningful error", issues.count == 1 && recorded == 4)
        do { _ = try ClipImage(data: Data(count: ClipImage.maximumBytes + 1)); fatalError("oversized image accepted") }
        catch ClipContentError.imageSize {}
        // An uncompressed, monochrome 8000×8000 TIFF is 8 MB on disk and 64 million pixels.
        let side: UInt32 = 8000
        let byteCount = side * side / 8
        var tiff = Data([0x49,0x49,42,0,8,0,0,0])
        func little<T: FixedWidthInteger>(_ n: T) {
            var value = n.littleEndian
            withUnsafeBytes(of: &value) { tiff.append(contentsOf: $0) }
        }
        let tags: [(UInt16,UInt16,UInt32)] = [
            (256,4,side),(257,4,side),(258,3,1),(259,3,1),(262,3,1),
            (273,4,8 + 2 + 9 * 12 + 4),(277,3,1),(278,4,side),(279,4,byteCount)
        ]
        little(UInt16(tags.count))
        for (tag, type, value) in tags { little(tag); little(type); little(UInt32(1)); little(value) }
        little(UInt32(0))
        tiff.append(Data(count: Int(byteCount)))
        do { _ = try ClipImage(data: tiff); fatalError("large pixel dimensions accepted") }
        catch ClipContentError.imagePixels {}
        try store.record(img.text, at: stamp)
        let matching = try store.search("图片 PNG", limit: 20, offset: 0)
        try expect("text label identical to image caption coexists", Set(matching.map(\.kind)) == [.image, .text])
        try store.record(.image(ClipImage(data: png(40))), at: stamp)
        try expect("two similarly labelled images preserved", try store.search("", filter: .init(kind: .image), limit: 20, offset: 0).count == 2)
        try store.prune(before: stamp.addingTimeInterval(1))
        try expect("prune removes only expired nonfavorites including their image bytes",
                   withDB(db) { number($0, "SELECT COUNT(payload) FROM clips;") } == 2)
        try store.delete(id: refs.id)
        try expect("delete discards file manifest", withDB(db) { number($0, "SELECT COUNT(payload) FROM clips;") } == 1)
        try expect("deleted payload not available", (try? store.content(for: refs)) == nil)
        try expect("deleting history left original directory", FileManager.default.fileExists(atPath: folder.path))
        try checkNativeImageReceivers(capture, board, sample: original)
        print("Passed native isolated image/file capture and restore, integrity, privacy, size and pixel bounds, missing refs, migration rollback, favorites, search and removal.")
    }
}
