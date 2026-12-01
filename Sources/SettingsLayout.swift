import AppKit

final class SettingsDocument: NSView {
    override var isFlipped: Bool { true }
}

enum SettingsLayout {
    static func caption(_ text: String) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: text)
        field.font = .systemFont(ofSize: 11.5)
        field.textColor = .secondaryLabelColor
        field.preferredMaxLayoutWidth = 427
        return field
    }

    static func row(_ title: String, _ controls: [NSView]) -> NSStackView {
        let name = NSTextField(labelWithString: title)
        name.setContentCompressionResistancePriority(.required, for: .horizontal)
        let row = NSStackView(views: [name, NSView()] + controls)
        row.spacing = 6
        return row
    }

    static func value(_ title: String, _ label: NSTextField) -> NSStackView {
        let name = caption(title)
        label.font = .monospacedDigitSystemFont(ofSize: 21, weight: .semibold)
        label.textColor = ShelfPalette.jade
        let stack = NSStackView(views: [name, label])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 2
        return stack
    }

    static func card(_ title: String, symbol: String, contents: [NSView]) -> NSView {
        let caption = NSTextField(labelWithString: title)
        caption.font = .systemFont(ofSize: 14, weight: .semibold)
        let glyph = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil)!)
        glyph.contentTintColor = ShelfPalette.jade
        glyph.widthAnchor.constraint(equalToConstant: 18).isActive = true
        let heading = NSStackView(views: [glyph, caption])
        heading.spacing = 6
        let body = NSStackView(views: [heading] + contents)
        body.orientation = .vertical
        body.alignment = .leading
        body.spacing = 9
        let box = NSBox()
        box.boxType = .custom
        box.fillColor = ShelfPalette.list
        box.borderColor = .separatorColor
        box.borderWidth = 0.5
        box.cornerRadius = 9
        let root = NSView()
        box.contentView = root
        box.contentViewMargins = .zero
        body.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(body)
        NSLayoutConstraint.activate([
            body.topAnchor.constraint(equalTo: root.topAnchor, constant: 13),
            body.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 15),
            body.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -15),
            body.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -13)
        ])
        contents.forEach { $0.widthAnchor.constraint(equalTo: body.widthAnchor).isActive = true }
        return box
    }

    static func byteCount(_ bytes: Int64) -> String {
        let units = ["B", "KiB", "MiB", "GiB", "TiB"]
        var value = Double(bytes), index = 0
        while value >= 1024 && index < units.count - 1 { value /= 1024; index += 1 }
        let number = value.formatted(.number.precision(.fractionLength(0...(index == 0 ? 0 : 1))))
        return "\(number) \(units[index])"
    }
}
