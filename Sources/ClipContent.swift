import AppKit
import ImageIO
import UniformTypeIdentifiers

enum ClipContentError: LocalizedError {
    case imageSize, imagePixels, invalidImage, unsupportedImage, invalidFiles, missingFiles([URL]), pasteboard, missingRecord

    var errorDescription: String? {
        switch self {
        case .imageSize: return "图片超过 20 MiB，未记录。"
        case .imagePixels: return "图片超过 4000 万像素，未记录。"
        case .invalidImage: return "图片数据不完整或无法解码。"
        case .unsupportedImage: return "这种图片格式暂不支持。"
        case .invalidFiles: return "无法读取这组本地文件的路径。"
        case .missingFiles(let urls):
            let names = urls.prefix(3).map(\.lastPathComponent).joined(separator: "、")
            return "找不到或无法访问\(urls.count)个项目（\(names)）。请检查原位置；剪贴板仍保留原内容。"
        case .pasteboard: return "剪贴板写入失败或已被其他应用更改，请重试。"
        case .missingRecord: return "这条记录已无法读取，请刷新列表。"
        }
    }
}

struct ClipImage {
    static let maximumBytes = 20 * 1024 * 1024
    static let maximumPixels = 40_000_000
    static let supported: [UTType] = [.png, .tiff, .jpeg, .heic, .gif]
    let data: Data
    let type: UTType
    let width: Int
    let height: Int

    init(data: Data) throws {
        guard data.count <= Self.maximumBytes else { throw ClipContentError.imageSize }
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let name = CGImageSourceGetType(source), let type = UTType(name as String),
              CGImageSourceGetStatus(source) == .statusComplete else { throw ClipContentError.invalidImage }
        guard Self.supported.contains(type) else { throw ClipContentError.unsupportedImage }
        // Keep every original frame. Bound their total pixel footprint before asking ImageIO to decode.
        let frames = CGImageSourceGetCount(source)
        guard frames > 0, frames <= 4096 else { throw ClipContentError.invalidImage }
        var remaining = Self.maximumPixels
        var first = (0, 0)
        for i in 0..<frames {
            guard let props = CGImageSourceCopyPropertiesAtIndex(source, i, nil) as? [CFString: Any],
                  let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
                  let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
                  w > 0, h > 0 else { throw ClipContentError.invalidImage }
            guard w <= remaining / h else { throw ClipContentError.imagePixels }
            remaining -= w * h
            if i == 0 { first = (w, h) }
        }
        guard Self.thumbnail(source: source, pixels: 8) != nil else { throw ClipContentError.invalidImage }
        self.data = data
        self.type = type
        (width, height) = first
    }

    var label: String {
        let format = type.preferredFilenameExtension?.uppercased() ?? "图片"
        let bytes = ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file)
        return "图片 · \(format)\n\(width) × \(height) 像素 · \(bytes)"
    }

    func previewImage() throws -> NSImage {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let image = Self.thumbnail(source: source, pixels: 1440) else { throw ClipContentError.invalidImage }
        return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }

    // These bytes come from an existing history record. Only frame zero is decoded.
    // Ask ImageIO for the final display-sized bitmap instead of creating the full original.
    static func rowThumbnail(data: Data) -> CGImage? {
        guard !data.isEmpty, data.count <= maximumBytes,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let name = CGImageSourceGetType(source), let type = UTType(name as String), supported.contains(type),
              CGImageSourceGetStatus(source) == .statusComplete,
              let dimensions = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (dimensions[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (dimensions[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0, width <= maximumPixels / height else { return nil }
        return thumbnail(source: source, pixels: 128)
    }

    private static func thumbnail(source: CGImageSource, pixels: Int) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: pixels
        ] as CFDictionary)
    }
}

enum ClipContent {
    case text(String)
    case image(ClipImage)
    case files([URL])

    static func validFiles(_ urls: [URL]) throws -> [URL] {
        // URL strings preserve order, escaped names and directory URLs without resolving symlinks or opening files.
        guard !urls.isEmpty, urls.count <= 4096,
              urls.allSatisfy({ url in
                  url.isFileURL && (url.host?.isEmpty != false || url.host?.lowercased() == "localhost") &&
                  url.path.hasPrefix("/") && !url.path.utf8.contains(0) && url.absoluteString.utf8.count <= 32768
              }) else { throw ClipContentError.invalidFiles }
        return urls
    }

    static func fileLabel(_ urls: [URL]) -> String {
        let names = urls.map { $0.lastPathComponent.isEmpty ? $0.path : $0.lastPathComponent }
        if names.count == 1 { return "\(names[0])\n文件 · 1 项" }
        return "文件 · \(names.count) 项\n" + names.joined(separator: "、")
    }
}
