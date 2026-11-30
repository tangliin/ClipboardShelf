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

final class HistoryResultView: NSTableCellView {
    private let glyph = NSImageView()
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
        for view in [glyph, title, snippet, stamp, keyHint] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        snippet.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        stamp.setContentCompressionResistancePriority(.required, for: .horizontal)
        stamp.setContentHuggingPriority(.required, for: .horizontal)
        titleCenter = title.centerYAnchor.constraint(equalTo: centerYAnchor)
        NSLayoutConstraint.activate([
            glyph.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            glyph.widthAnchor.constraint(equalToConstant: 18), glyph.heightAnchor.constraint(equalToConstant: 18),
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

    func display(_ row: ResultRow, favorite: Bool, date: String, number: Int?, symbol: String = "doc.plaintext") {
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

    private func marked(_ text: String, ranges: [NSRange]) -> NSAttributedString {
        let result = NSMutableAttributedString(string: text)
        for range in ranges {
            result.addAttributes([.backgroundColor: ShelfPalette.match, .foregroundColor: ShelfPalette.markInk], range: range)
        }
        return result
    }
}
