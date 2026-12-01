import AppKit

enum ShelfPalette {
    static let paper = color("ShelfPaper", (0.968, 0.959, 0.935), (0.122, 0.128, 0.124))
    static let list = color("ShelfList", (0.998, 0.992, 0.974), (0.151, 0.158, 0.153))
    static let jade = color("ShelfJade", (0.090, 0.375, 0.306), (0.535, 0.845, 0.731))
    static let selected = color("ShelfSelected", (0.871, 0.934, 0.897), (0.157, 0.278, 0.225))
    static let match = color("ShelfMatch", (0.780, 0.902, 0.812), (0.211, 0.360, 0.287))
    static let markInk = color("ShelfMatchInk", (0.057, 0.256, 0.177), (0.855, 0.975, 0.887))

    private static func color(_ name: String, _ light: (CGFloat, CGFloat, CGFloat),
                              _ dark: (CGFloat, CGFloat, CGFloat)) -> NSColor {
        NSColor(name: NSColor.Name(name)) { appearance in
            let rgb = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: rgb.0, green: rgb.1, blue: rgb.2, alpha: 1)
        }
    }
}

final class ShelfPaperView: NSView {
    override var isOpaque: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        ShelfPalette.paper.setFill()
        dirtyRect.fill()
    }
}

final class HistoryResultRowView: NSTableRowView {
    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
    override func drawSelection(in dirtyRect: NSRect) {
        guard selectionHighlightStyle != .none else { return }
        let card = NSBezierPath(roundedRect: bounds.insetBy(dx: 4, dy: 2), xRadius: 7, yRadius: 7)
        ShelfPalette.selected.setFill()
        card.fill()
        if NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast {
            ShelfPalette.jade.setStroke()
            card.lineWidth = 1.5
            card.stroke()
        }
    }
}

// The photo symbol remains available while a thumbnail is being loaded or cannot be decoded.
final class ShelfImageTile: NSView {
    private(set) var picture: NSImage?
    private(set) var favorite = false
    private static let fallback = NSImage(systemSymbolName: "photo", accessibilityDescription: nil)
    private static let star = NSImage(systemSymbolName: "star.fill", accessibilityDescription: nil)

    func display(_ image: CGImage?, favorite: Bool) {
        picture = image.map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) }
        self.favorite = favorite
        needsDisplay = true
    }

    static func fitted(_ size: NSSize, inside rect: NSRect) -> NSRect {
        guard size.width > 0, size.height > 0 else { return .zero }
        let ratio = min(rect.width / size.width, rect.height / size.height)
        let width = size.width * ratio, height = size.height * ratio
        return NSRect(x: rect.midX - width / 2, y: rect.midY - height / 2, width: width, height: height)
    }

    override func draw(_ dirtyRect: NSRect) {
        let tile = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 5, yRadius: 5)
        NSGraphicsContext.saveGraphicsState()
        tile.addClip()
        NSColor.controlBackgroundColor.setFill()
        bounds.fill()
        if let picture {
            NSColor.quaternaryLabelColor.setFill()
            let side = 5
            for y in stride(from: 0, to: Int(ceil(bounds.height)), by: side) {
                for x in stride(from: (y / side % 2) * side, to: Int(ceil(bounds.width)), by: side * 2) {
                    NSRect(x: x, y: y, width: side, height: side).fill()
                }
            }
            picture.draw(in: Self.fitted(picture.size, inside: bounds), from: .zero,
                         operation: .sourceOver, fraction: 1, respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high])
        } else {
            Self.fallback?.withSymbolConfiguration(.init(hierarchicalColor: .secondaryLabelColor))?
                .draw(in: NSRect(x: bounds.midX - 9, y: bounds.midY - 7, width: 18, height: 14))
        }
        NSGraphicsContext.restoreGraphicsState()
        NSColor.separatorColor.setStroke()
        tile.lineWidth = 0.75
        tile.stroke()
        if favorite {
            let badge = NSRect(x: bounds.maxX - 16, y: bounds.minY, width: 16, height: 16)
            ShelfPalette.paper.setFill()
            NSBezierPath(ovalIn: badge).fill()
            Self.star?.withSymbolConfiguration(.init(hierarchicalColor: ShelfPalette.jade))?.draw(in: badge.insetBy(dx: 2, dy: 2))
        }
    }
}

final class HistoryResultView: NSTableCellView {
    private let glyph = NSImageView()
    let imageTile = ShelfImageTile()
    private var glyphWidth: NSLayoutConstraint!
    private var thumbnailID: Int64?
    private weak var thumbnails: HistoryThumbnails?
    private var cancelThumbnail: (() -> Void)?
    private var didRequest = false
    private let title = NSTextField(labelWithString: "")
    private let snippet = NSTextField(labelWithString: "")
    private let stamp = NSTextField(labelWithString: "")
    private let keyHint = NSTextField(labelWithString: "")
    private var titleCenter: NSLayoutConstraint!

    override init(frame: NSRect) {
        super.init(frame: frame)
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        snippet.font = .systemFont(ofSize: 12)
        snippet.textColor = .secondaryLabelColor
        stamp.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        stamp.textColor = .secondaryLabelColor
        keyHint.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
        keyHint.textColor = .secondaryLabelColor
        keyHint.alignment = .right
        for label in [title, snippet, stamp, keyHint] {
            label.maximumNumberOfLines = 1
            label.lineBreakMode = .byTruncatingTail
            label.cell?.usesSingleLineMode = true
        }
        imageTile.isHidden = true
        for view in [glyph, imageTile, title, snippet, stamp, keyHint] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        snippet.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        stamp.setContentCompressionResistancePriority(.required, for: .horizontal)
        stamp.setContentHuggingPriority(.required, for: .horizontal)
        titleCenter = title.centerYAnchor.constraint(equalTo: centerYAnchor)
        glyphWidth = glyph.widthAnchor.constraint(equalToConstant: 18)
        NSLayoutConstraint.activate([
            imageTile.leadingAnchor.constraint(equalTo: glyph.leadingAnchor),
            imageTile.centerYAnchor.constraint(equalTo: centerYAnchor),
            imageTile.widthAnchor.constraint(equalToConstant: 64), imageTile.heightAnchor.constraint(equalToConstant: 38),
            glyph.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            glyphWidth, glyph.heightAnchor.constraint(equalToConstant: 18),
            glyph.centerYAnchor.constraint(equalTo: centerYAnchor),
            title.leadingAnchor.constraint(equalTo: glyph.trailingAnchor, constant: 10),
            title.trailingAnchor.constraint(equalTo: stamp.leadingAnchor, constant: -12),
            titleCenter,
            snippet.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            snippet.trailingAnchor.constraint(equalTo: title.trailingAnchor),
            snippet.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 2),
            stamp.centerYAnchor.constraint(equalTo: centerYAnchor),
            stamp.trailingAnchor.constraint(equalTo: keyHint.leadingAnchor, constant: -12),
            keyHint.widthAnchor.constraint(equalToConstant: 24),
            keyHint.centerYAnchor.constraint(equalTo: centerYAnchor),
            keyHint.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12)
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.cell)
    }

    required init?(coder: NSCoder) { fatalError("HistoryResultView is built in code") }

    func display(_ row: ResultRow, favorite: Bool, date: String, number: Int?, symbol: String = "doc.plaintext",
                 imageID: Int64? = nil, thumbnails: HistoryThumbnails? = nil) {
        unbindThumbnail()
        thumbnailID = imageID
        self.thumbnails = thumbnails
        imageTile.isHidden = imageID == nil
        glyph.isHidden = imageID != nil
        glyphWidth.constant = imageID == nil ? 18 : 64
        imageTile.display(nil, favorite: favorite)
        needsDisplay = true
        title.attributedStringValue = marked(row.title, ranges: row.titleMatches)
        snippet.attributedStringValue = marked(row.snippet, ranges: row.snippetMatches)
        snippet.isHidden = row.snippet.isEmpty || row.snippet == row.title
        titleCenter.constant = snippet.isHidden ? 0 : -8.5
        stamp.stringValue = date
        keyHint.stringValue = number.map { "⌘\($0)" } ?? ""
        glyph.image = NSImage(systemSymbolName: favorite ? "star.fill" : symbol, accessibilityDescription: nil)
        glyph.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
        glyph.contentTintColor = favorite ? ShelfPalette.jade : .secondaryLabelColor
        setAccessibilityLabel([favorite ? "收藏" : "", row.title, snippet.isHidden ? "" : row.snippet,
                               date, keyHint.stringValue].filter { !$0.isEmpty }.joined(separator: "，"))
    }

    override func viewWillDraw() {
        super.viewWillDraw()
        guard window?.isVisible == true, !visibleRect.isEmpty,
              !didRequest, let id = thumbnailID, let thumbnails else { return }
        didRequest = true
        cancelThumbnail = thumbnails.request(id: id) { [weak self] image in
            guard let self, self.thumbnailID == id else { return }
            self.imageTile.display(image, favorite: self.imageTile.favorite)
        }
    }

    func unbindThumbnail() {
        cancelThumbnail?()
        cancelThumbnail = nil
        thumbnailID = nil
        thumbnails = nil
        didRequest = false
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        unbindThumbnail()
        imageTile.display(nil, favorite: false)
    }

    private func marked(_ text: String, ranges: [NSRange]) -> NSAttributedString {
        let result = NSMutableAttributedString(string: text)
        for range in ranges {
            result.addAttributes([.backgroundColor: ShelfPalette.match, .foregroundColor: ShelfPalette.markInk], range: range)
        }
        return result
    }
}
