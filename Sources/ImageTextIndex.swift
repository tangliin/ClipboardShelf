import Foundation
import ImageIO
import Vision

/// One image at a time, using only the system's on-device text recognition.
final class ImageTextIndex {
    private let store: HistoryStore
    private let recognize: (ClipImage) throws -> String
    private let onChange: () -> Void
    private let worker = DispatchQueue(label: "ClipboardShelf.ImageText", qos: .utility)
    private let lock = NSLock()
    private var running = false
    private var requested = false

    init(store: HistoryStore, recognize: @escaping (ClipImage) throws -> String = ImageTextIndex.readText,
         onChange: @escaping () -> Void) {
        self.store = store
        self.recognize = recognize
        self.onChange = onChange
    }

    func start() {
        lock.lock()
        requested = true
        let launch = !running
        running = true
        lock.unlock()
        if launch { worker.async { [weak self] in self?.run() } }
    }

    private func run() {
        var before = Int64.max
        var failed = false
        var changed = false
        var lastRefresh = Date.distantPast
        while true {
            lock.lock()
            if requested { requested = false; before = .max }
            lock.unlock()
            var candidate: Int64?
            do {
                candidate = try store.nextImageToIndex(before: before)
                if let id = candidate {
                    before = id
                    try autoreleasepool {
                        guard case let .image(image) = try store.content(id: id) else { return }
                        let text = try recognize(image).trimmingCharacters(in: .whitespacesAndNewlines)
                        try store.saveRecognizedText(text, id: id)
                        changed = true
                    }
                }
            } catch ClipContentError.missingRecord {
                // The user may delete a clip or change the quota while recognition is underway.
            } catch {
                failed = true
            }
            if changed && (candidate == nil || Date().timeIntervalSince(lastRefresh) >= 0.5) {
                DispatchQueue.main.async(execute: onChange)
                changed = false
                lastRefresh = Date()
            }
            if candidate == nil {
                lock.lock()
                let restart = requested
                if !restart { running = false }
                lock.unlock()
                if !restart { break }
            }
        }
        // A temporarily unavailable recognizer never permanently marks an image as blank.
        if failed { worker.asyncAfter(deadline: .now() + 300) { [weak self] in self?.start() } }
    }

    static func readText(_ image: ClipImage) throws -> String {
        guard let source = CGImageSourceCreateWithData(image.data as CFData, nil),
              let frame = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: 4096
              ] as CFDictionary) else { throw ClipContentError.invalidImage }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        let supported = try request.supportedRecognitionLanguages()
        let languages = ["zh-Hans", "zh-Hant", "en-US"].filter(supported.contains)
        if !languages.isEmpty { request.recognitionLanguages = languages }
        request.usesLanguageCorrection = true
        try VNImageRequestHandler(cgImage: frame).perform([request])
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
    }
}
