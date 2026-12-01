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
    private var loadRecognition: (() throws -> String?)?
    private var copyRecognition: ((String) throws -> Void)?
    private var recognition: String?
    private var recognitionQuery = ""
    private weak var recognizedView: NSTextView?
    private weak var recognizedStatus: NSTextField?
    private weak var copyButton: NSButton?

    func show(text: String, query: String, from parent: NSWindow) {
        showText(text, query: query, title: "全文预览", from: parent)
    }

    func show(_ content: ClipContent, query: String, from parent: NSWindow,
              recognized: (() throws -> String?)? = nil, copyText: ((String) throws -> Void)? = nil) throws {
        switch content {
        case .text(let text):
            show(text: text, query: query, from: parent)
        case .files(let urls):
            let details = urls.map { "\($0.lastPathComponent)\n\($0.path)" }.joined(separator: "\n\n")
            showText(details, query: query, title: "文件预览 · \(urls.count) 项", from: parent)
        case .image(let image):
            // NSImageView advertises the bitmap's natural width as its intrinsic size.
            // A flexible viewport keeps large images inside the parent window's preview sheet.
            let viewport = NSView()
            let view = NSImageView(frame: viewport.bounds)
            view.autoresizingMask = [.width, .height]
            view.image = try image.previewImage()
            view.imageScaling = .scaleProportionallyDown
            view.setAccessibilityLabel(image.label)
            viewport.addSubview(view)
            let title = image.label.replacingOccurrences(of: "\n", with: " · ")
            guard let recognized, let copyText else {
                present(title: title, body: viewport, firstResponder: nil, from: parent)
                return
            }
            let caption = NSTextField(labelWithString: "图中文字")
            caption.font = .systemFont(ofSize: 13, weight: .semibold)
            let status = NSTextField(labelWithString: "")
            status.font = .systemFont(ofSize: 11)
            status.textColor = .secondaryLabelColor
            let copy = NSButton(title: "复制图中文字", target: self, action: #selector(copyRecognizedText))
            copy.identifier = .init("copyRecognizedText")
            let header = NSStackView(views: [caption, status, NSView(), copy])
            let scroll = NSTextView.scrollableTextView()
            let text = scroll.documentView as! NSTextView
            text.isEditable = false
            text.isSelectable = true
            text.isRichText = false
            text.textContainerInset = .init(width: 6, height: 4)
            text.setAccessibilityLabel("图中文字")
            let group = NSStackView(views: [viewport, header, scroll])
            group.orientation = .vertical
            group.alignment = .leading
            group.spacing = 6
            for element in [viewport, header, scroll] as [NSView] {
                element.widthAnchor.constraint(equalTo: group.widthAnchor).isActive = true
            }
            scroll.heightAnchor.constraint(equalToConstant: 82).isActive = true
            loadRecognition = recognized
            copyRecognition = copyText
            recognitionQuery = query
            recognizedView = text
            recognizedStatus = status
            copyButton = copy
            present(title: title, body: group, firstResponder: nil, from: parent)
            refreshRecognition()
        }
    }

    func refreshRecognition() {
        guard let loadRecognition, let view = recognizedView, let status = recognizedStatus, let copyButton else { return }
        do {
            let value = try loadRecognition()
            if recognition != value || view.string != (value ?? "") {
                recognition = value
                _ = setContents(value ?? "", query: recognitionQuery, in: view)
            }
            copyButton.isEnabled = value?.isEmpty == false
            status.stringValue = value == nil ? "正在本机识别…" : (value?.isEmpty == true ? "未识别到文字" : "")
        } catch {
            recognition = nil
            view.string = ""
            copyButton.isEnabled = false
            status.stringValue = "暂时无法读取识别结果"
        }
    }

    @objc private func copyRecognizedText() {
        guard let recognition, !recognition.isEmpty, let copyRecognition else { return }
        do { try copyRecognition(recognition); recognizedStatus?.stringValue = "已复制" }
        catch { recognizedStatus?.stringValue = "复制失败，请重试" }
    }

    private func showText(_ text: String, query: String, title: String, from parent: NSWindow) {
        let scroll = NSTextView.scrollableTextView()
        let view = scroll.documentView as! NSTextView
        view.isEditable = false
        view.isSelectable = true
        view.isRichText = false
        view.textContainerInset = NSSize(width: 10, height: 10)
        view.setAccessibilityLabel("记录全文")
        scroll.borderType = .bezelBorder
        let firstMatch = setContents(text, query: query, in: view)

        present(title: title, body: scroll, firstResponder: view, from: parent)
        view.scrollRangeToVisible(firstMatch ?? NSRange(location: 0, length: 0))
    }

    private func present(title: String, body: NSView, firstResponder: NSResponder?, from parent: NSWindow) {
        guard sheet == nil, parent.attachedSheet == nil else { return }
        let bounds = NSRect(x: 0, y: 0, width: min(760, max(380, parent.frame.width - 40)),
                            height: min(460, max(260, parent.frame.height - 64)))
        let panel = PreviewSheet(contentRect: bounds, styleMask: [.titled],
                                 backing: .buffered, defer: false)
        panel.title = title
        panel.isReleasedWhenClosed = false
        panel.onDismiss = { [weak self] in self?.dismiss() }

        let done = NSButton(title: "关闭", target: self, action: #selector(dismiss))
        done.bezelStyle = .rounded
        let root = NSView()
        panel.contentView = root
        for child in [body, done] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(child)
        }
        NSLayoutConstraint.activate([
            body.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            body.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            body.topAnchor.constraint(equalTo: root.topAnchor, constant: 14),
            body.bottomAnchor.constraint(equalTo: done.topAnchor, constant: -10),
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
            self?.loadRecognition = nil
            self?.copyRecognition = nil
            self?.recognition = nil
            if let parent, parent.isVisible, let previous { parent.makeFirstResponder(previous) }
        }
        panel.makeFirstResponder(firstResponder ?? done)
        root.layoutSubtreeIfNeeded()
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
