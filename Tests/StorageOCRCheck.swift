import AppKit
import CoreText
import SQLite3

@main
struct StorageOCRCheck {
    static func check(_ label: String, _ test: @autoclosure () throws -> Bool) throws {
        if try !test() { throw NSError(domain: label, code: 1) }
    }

    static func poster() throws -> ClipImage {
        let canvas = CGContext(data: nil, width: 820, height: 260, bitsPerComponent: 8, bytesPerRow: 0,
                               space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        canvas.setFillColor(CGColor(gray: 1, alpha: 1))
        canvas.fill(CGRect(x: 0, y: 0, width: 820, height: 260))
        for (line, y) in [("周末读书会", 155), ("Meeting 2026", 42)] {
            let text = NSAttributedString(string: line, attributes: [.font: NSFont.systemFont(ofSize: 64), .foregroundColor: NSColor.black])
            canvas.textPosition = CGPoint(x: 40, y: y)
            CTLineDraw(CTLineCreateWithAttributedString(text), canvas)
        }
        let bytes = NSBitmapImageRep(cgImage: canvas.makeImage()!).representation(using: .png, properties: [:])!
        return try ClipImage(data: bytes)
    }

    static func main() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("history.sqlite")
        let now = Date()
        let image = try poster()
        let store = try HistoryStore(url: url)
        let old = try store.record("old text", at: now.addingTimeInterval(-5))
        let img = try store.record(.image(image), at: now)
        let same = try store.record(.image(image), at: now)
        try check("dedup returns stable media ID", img == same)
        try check("newly captured image queued", try store.nextImageToIndex(before: .max) == img)
        let before = try store.storageUsage()
        try check("default is unlimited and counts original only once", before.limitBytes == 0 && before.imageBytes == Int64(image.data.count))
        var notified = false
        let index = ImageTextIndex(store: store) { notified = true }
        index.start()
        index.start()
        let end = Date().addingTimeInterval(45)
        while !notified && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.03)) }
        let recognized = try store.recognizedText(id: img) ?? ""
        try check("real multilingual local recognition", notified && recognized.contains("读书") && recognized.localizedCaseInsensitiveContains("meeting"))
        try store.setFavorite(id: img, favorite: true, name: "海报")
        let hit = try store.search("海报 meeting 读书", filter: .init(kind: .image), limit: 1, offset: 0)
        try check("multi-term alias and OCR search", hit.first?.id == img && hit.first!.searchText.contains("读书") && !hit.first!.text.contains("读书"))
        guard case .image(let original) = try store.content(id: img) else { fatalError("Lost original") }
        try check("preserve bytes", original.data == image.data)
        try check("OCR included in quota", try store.storageUsage().totalBytes == before.totalBytes + Int64("海报".utf8.count + recognized.utf8.count))
        try store.setStorageLimit(bytes: 1)
        try check("favorites alone may exceed", try store.search("",limit:10,offset:0).map(\.id) == [img])
        try check("removed queue references report missing", (try? store.content(id: old)) == nil)
        let restored = try HistoryStore(url: url)
        try check("limit and OCR persist", try restored.storageUsage().limitBytes == 1 && restored.recognizedText(id: img) == recognized)
        try restored.setFavorite(id: img, favorite: false, name: "")
        try check("unfavorite enforces quota and drops derived text", try restored.storageUsage().totalBytes == 0 && restored.recognizedText(id: img) == nil)
        try restored.setStorageLimit(bytes: 6)
        for value in ["abc","def","ghi"] { try restored.record(value, at: now) }
        try check("oldest-first with deterministic tie break", try restored.search("",limit:10,offset:0).map(\.text) == ["ghi","def"])
        try restored.setStorageLimit(bytes: 0)
        try restored.record("unlimited again", at: now)
        // Simulate a stale result arriving after deletion.
        try restored.saveRecognizedText("stale", id: img)
        try check("late OCR cannot resurrect deleted data", try restored.search("stale",limit:1,offset:0).isEmpty)
        print("Passed local bilingual OCR, original bytes, search, durable quotas, accounting, order, favorite protection, and stale references.")
    }
}
