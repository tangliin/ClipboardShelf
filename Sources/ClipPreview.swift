import AppKit
import Carbon.HIToolbox

private final class PreviewSheet: NSPanel {
    var onDismiss: (() -> Void)?

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown,
           event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
           event.keyCode == UInt16(kVK_Escape) || event.keyCode == UInt16(kVK_Space) {
            onDismiss?()
            return
        }
        super.sendEvent(event)
    }
}

final class ClipPreview: NSObject {
    private var sheet: PreviewSheet?

    func show(text: String, query: String, from parent: NSWindow) {
        guard sheet == nil, parent.attachedSheet == nil else { return }
        let bounds = NSRect(x: 0, y: 0, width: min(760, max(380, parent.frame.width - 40)),
                            height: min(460, max(260, parent.frame.height - 64)))
        let panel = PreviewSheet(contentRect: bounds, styleMask: [.titled],
                                 backing: .buffered, defer: false)
        panel.title = "全文预览"
        panel.isReleasedWhenClosed = false
        panel.onDismiss = { [weak self] in self?.dismiss() }

        let scroll = NSTextView.scrollableTextView()
        let view = scroll.documentView as! NSTextView
        view.isEditable = false
        view.isSelectable = true
        view.isRichText = false
        view.textContainerInset = NSSize(width: 10, height: 10)
        view.setAccessibilityLabel("记录全文")
        scroll.borderType = .bezelBorder
        let firstMatch = setContents(text, query: query, in: view)

        let done = NSButton(title: "关闭", target: self, action: #selector(dismiss))
        done.bezelStyle = .rounded
        let root = NSView()
        panel.contentView = root
        for child in [scroll, done] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(child)
        }
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            scroll.topAnchor.constraint(equalTo: root.topAnchor, constant: 14),
            scroll.bottomAnchor.constraint(equalTo: done.topAnchor, constant: -10),
            done.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            done.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -10)
        ])

        sheet = panel
        let responder = parent.firstResponder
        // A field editor can be detached when the sheet takes focus. Restore its owning control.
        let previous = (responder as? NSTextView).flatMap { $0.isFieldEditor ? $0.delegate as? NSControl : nil }
                        ?? responder
        parent.beginSheet(panel) { [weak self, weak parent, weak previous] _ in
            self?.sheet = nil
            if let parent, parent.isVisible, let previous { parent.makeFirstResponder(previous) }
        }
        panel.makeFirstResponder(view)
        root.layoutSubtreeIfNeeded()
        view.scrollRangeToVisible(firstMatch ?? NSRange(location: 0, length: 0))
    }

    @objc func dismiss() {
        guard let sheet, let parent = sheet.sheetParent else { return }
        parent.endSheet(sheet)
    }

    private func setContents(_ text: String, query: String, in view: NSTextView) -> NSRange? {
        let contents = NSMutableAttributedString(string: text, attributes: [
            .font: NSFont.preferredFont(forTextStyle: .body), .foregroundColor: NSColor.textColor
        ])
        var first: NSRange?
        let original = text as NSString
        for word in SearchTerms(query).words {
            var start = 0
            while start < original.length {
                let rest = NSRange(location: start, length: original.length - start)
                let match = original.range(of: word, options: SearchTerms.options, range: rest)
                guard match.location != NSNotFound, match.length > 0 else { break }
                contents.addAttributes([.backgroundColor: NSColor.findHighlightColor,
                                        .foregroundColor: NSColor.black], range: match)
                if match.location < (first?.location ?? NSNotFound) { first = match }
                start = NSMaxRange(match)
            }
        }
        view.textStorage?.setAttributedString(contents)
        return first
    }
}
