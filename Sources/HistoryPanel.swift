import AppKit

private final class HistoryTableView: NSTableView {
    var acceptSelection: (() -> Void)?
    var closePanel: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 36, 76: acceptSelection?()
        case 53: closePanel?()
        default: super.keyDown(with: event)
        }
    }
}

final class HistoryPanel: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    private let search: (String, Int, Int) throws -> [Clip]
    private let choose: (Clip) -> Void
    private let delete: (Int64) throws -> Void
    private let getDays: () -> Int
    private let setDays: (Int) throws -> Void

    private let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
                                 styleMask: [.titled, .closable, .resizable],
                                 backing: .buffered, defer: false)
    private let query = NSSearchField()
    private let table = HistoryTableView()
    private let daysField = NSTextField()
    private let more = NSButton(title: "显示更多", target: nil, action: nil)
    private let remove = NSButton(title: "删除所选", target: nil, action: nil)
    private let copyButton = NSButton(title: "复制所选", target: nil, action: nil)
    private let shortcutLabel = NSTextField(labelWithString: "")
    private let shortcutRow = NSStackView()
    private let recordingMessage = NSTextField(wrappingLabelWithString: "")
    private var currentShortcut: (() -> String)?
    private var changeShortcut: ((ShortcutChord) throws -> Void)?
    private var recordingAlert: NSAlert?
    private var recordingMonitor: Any?
    private let status = NSTextField(labelWithString: "")
    private let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        formatter.doesRelativeDateFormatting = true
        return formatter
    }()

    private let pageSize = 80
    private var clips: [Clip] = []
    private var canLoadMore = false
    private var didPosition = false

    init(search: @escaping (String, Int, Int) throws -> [Clip],
         choose: @escaping (Clip) -> Void,
         delete: @escaping (Int64) throws -> Void,
         getDays: @escaping () -> Int,
         setDays: @escaping (Int) throws -> Void) {
        self.search = search
        self.choose = choose
        self.delete = delete
        self.getDays = getDays
        self.setDays = setDays
        super.init()
        buildWindow()
    }

    func configureShortcut(current: @escaping () -> String,
                           change: @escaping (ShortcutChord) throws -> Void) {
        currentShortcut = current
        changeShortcut = change
        shortcutLabel.stringValue = current()
        shortcutRow.isHidden = false
    }

    func keepCurrentShortcutIfRecording() -> Bool {
        guard let sheet = recordingAlert?.window, NSApp.isActive, sheet.isKeyWindow else { return false }
        finishRecording()
        return true
    }

    var isVisible: Bool { window.isVisible }

    func show() {
        if !didPosition {
            window.center()
            didPosition = true
        }
        if let currentShortcut { shortcutLabel.stringValue = currentShortcut() }
        query.stringValue = ""
        daysField.stringValue = String(getDays())
        load(limit: pageSize, preservingID: nil)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(query)
    }

    func dismiss() {
        finishRecording()
        window.orderOut(nil)
    }

    func refresh() {
        guard isVisible else { return }
        load(limit: max(pageSize, clips.count), preservingID: selected?.id)
    }

    private func buildWindow() {
        window.title = "拾贴"
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 540, height: 390)
        NotificationCenter.default.addObserver(self, selector: #selector(recordingFocusLost(_:)),
                                               name: NSWindow.willCloseNotification, object: window)
        NotificationCenter.default.addObserver(self, selector: #selector(recordingFocusLost(_:)),
                                               name: NSApplication.didResignActiveNotification, object: NSApp)
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        window.level = .floating
        window.hidesOnDeactivate = false

        query.placeholderString = "搜索剪贴板历史"
        query.setAccessibilityLabel("搜索剪贴板历史")
        query.delegate = self
        query.sendsSearchStringImmediately = true
        query.controlSize = .large
        window.initialFirstResponder = query

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder
        table.delegate = self
        table.dataSource = self
        table.usesAlternatingRowBackgroundColors = true
        table.rowHeight = 30
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.allowsColumnReordering = false
        table.allowsEmptySelection = true
        table.target = self
        table.doubleAction = #selector(acceptClickedRow)
        table.acceptSelection = { [weak self] in self?.acceptSelected() }
        table.closePanel = { [weak self] in self?.dismiss() }
        let content = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("content"))
        content.title = "内容"
        content.width = 408
        content.minWidth = 160
        let time = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("time"))
        time.title = "复制时间"
        time.width = 155
        time.minWidth = 96
        table.addTableColumn(content)
        table.addTableColumn(time)
        table.setAccessibilityLabel("剪贴板历史记录")
        scroll.documentView = table

        more.target = self
        more.action = #selector(loadMore)
        remove.target = self
        remove.action = #selector(removeSelected)
        copyButton.target = self
        copyButton.action = #selector(acceptSelected)
        let items = NSStackView(views: [more, NSView(), remove, copyButton])
        items.spacing = 8

        let retention = NSTextField(labelWithString: "历史保留")
        daysField.alignment = .center
        daysField.setAccessibilityLabel("历史保留天数")
        daysField.target = self
        daysField.action = #selector(applyDays)
        daysField.widthAnchor.constraint(equalToConstant: 64).isActive = true
        let apply = NSButton(title: "应用", target: self, action: #selector(applyDays))
        let settings = NSStackView(views: [retention, daysField, NSTextField(labelWithString: "天"), apply, NSView()])
        settings.spacing = 6

        let editShortcut = NSButton(title: "更改快捷键", target: self, action: #selector(beginRecording))
        let resetShortcut = NSButton(title: "恢复默认", target: self, action: #selector(restoreShortcut))
        resetShortcut.toolTip = "恢复默认快捷键 " + ShortcutChord.standard.label
        shortcutRow.spacing = 8
        shortcutLabel.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .medium)
        for view in [NSTextField(labelWithString: "全局快捷键"), shortcutLabel, editShortcut, resetShortcut, NSView()] {
            shortcutRow.addArrangedSubview(view)
        }
        shortcutRow.isHidden = true

        status.font = .preferredFont(forTextStyle: .footnote)
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingTail
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let root = NSView()
        window.contentView = root
        let stack = NSStackView(views: [query, scroll, items, settings, shortcutRow, status])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 14),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -14)
        ])
        for view in [query, scroll, items, settings, shortcutRow, status] {
            view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        scroll.setContentHuggingPriority(.defaultLow, for: .vertical)
    }

    @objc private func beginRecording() {
        guard recordingAlert == nil, window.attachedSheet == nil, changeShortcut != nil else { return }
        let alert = NSAlert()
        alert.messageText = "按下新的全局快捷键"
        alert.informativeText = "按住 ⌘、⌃ 或 ⌥，再按另一个键。可叠加 ⇧。按 Esc 取消。若其他应用先响应，请换一组键。"
        alert.addButton(withTitle: "取消")
        recordingMessage.stringValue = "当前快捷键 " + (currentShortcut?() ?? "")
        recordingMessage.toolTip = nil
        recordingMessage.textColor = .secondaryLabelColor
        recordingMessage.frame = NSRect(x: 0, y: 0, width: 300, height: 46)
        alert.accessoryView = recordingMessage
        recordingAlert = alert
        alert.beginSheetModal(for: window) { [weak self, weak alert] _ in
            guard let self, let alert, self.recordingAlert === alert else { return }
            self.clearRecording()
        }
        let sheet = alert.window
        NotificationCenter.default.addObserver(self, selector: #selector(recordingFocusLost(_:)),
                                               name: NSWindow.didResignKeyNotification, object: sheet)
        // A local monitor runs before menu key equivalents such as Command+letter.
        recordingMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak sheet] event in
            guard let self, let sheet, NSApp.isActive, sheet.isKeyWindow,
                  self.recordingAlert?.window === sheet,
                  event.window == nil || event.window === sheet else { return event }
            let modifiers = event.modifierFlags.intersection([.command, .option, .shift, .control])
            if event.keyCode == 53 && modifiers.isEmpty {
                self.finishRecording()
            } else if !event.isARepeat {
                do {
                    let chord = try ShortcutChord(event: event)
                    try self.applyShortcut(chord)
                    self.finishRecording()
                } catch {
                    self.recordingMessage.textColor = .systemRed
                    self.recordingMessage.stringValue = error.localizedDescription
                    self.recordingMessage.toolTip = error.localizedDescription
                }
            }
            return nil
        }
    }

    private func clearRecording() {
        if let monitor = recordingMonitor { NSEvent.removeMonitor(monitor) }
        recordingMonitor = nil
        if let sheet = recordingAlert?.window {
            NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: sheet)
        }
        recordingAlert = nil
    }

    @objc private func recordingFocusLost(_ notification: Notification) {
        finishRecording()
    }

    private func finishRecording() {
        guard let sheet = recordingAlert?.window else { return }
        clearRecording()
        if sheet.sheetParent === window { window.endSheet(sheet) }
    }

    @objc private func restoreShortcut() {
        do { try applyShortcut(.standard) }
        catch { note(error.localizedDescription, error: true) }
    }

    private func applyShortcut(_ chord: ShortcutChord) throws {
        guard let changeShortcut else { return }
        try changeShortcut(chord)
        shortcutLabel.stringValue = currentShortcut?() ?? chord.label
        note("全局快捷键已设为 " + shortcutLabel.stringValue)
    }

    deinit {
        if let monitor = recordingMonitor { NSEvent.removeMonitor(monitor) }
        NotificationCenter.default.removeObserver(self)
    }

    private var selected: Clip? {
        let row = table.selectedRow
        return clips.indices.contains(row) ? clips[row] : nil
    }

    private func updateSelectionButtons() {
        remove.isEnabled = selected != nil
        copyButton.isEnabled = selected != nil
    }

    private func note(_ message: String, error: Bool = false) {
        status.textColor = error ? .systemRed : .secondaryLabelColor
        status.stringValue = message
        status.toolTip = message
    }

    private func load(limit: Int, preservingID: Int64?) {
        do {
            // Fetch one extra item so the last page has no redundant “more” button.
            let results = try search(query.stringValue, limit + 1, 0)
            clips = Array(results.prefix(limit))
            canLoadMore = results.count > limit
            let row = preservingID.flatMap { id in clips.firstIndex { $0.id == id } } ?? 0
            table.reloadData()
            if clips.indices.contains(row) {
                table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                table.scrollRowToVisible(row)
            }
            if clips.isEmpty {
                note(query.stringValue.isEmpty ? "还没有记录。复制一段文字后，就能在这里找到。" : "没有找到匹配的记录。")
            } else {
                note("↑↓ 选择，回车复制，回到原应用后按 ⌘V 粘贴。")
            }
        } catch {
            clips.removeAll()
            canLoadMore = false
            table.reloadData()
            note("读取历史失败：" + error.localizedDescription, error: true)
        }
        more.isEnabled = canLoadMore
        updateSelectionButtons()
    }

    @objc private func loadMore() {
        guard canLoadMore else { return }
        let firstNewRow = clips.count
        load(limit: firstNewRow + pageSize, preservingID: selected?.id)
        if clips.indices.contains(firstNewRow) {
            table.selectRowIndexes(IndexSet(integer: firstNewRow), byExtendingSelection: false)
            table.scrollRowToVisible(firstNewRow)
        }
    }

    @objc private func acceptSelected() {
        guard let clip = selected else { return }
        choose(clip)
    }

    @objc private func acceptClickedRow() {
        guard clips.indices.contains(table.clickedRow) else { return }
        let clip = clips[table.clickedRow]
        choose(clip)
    }

    @objc private func removeSelected() {
        guard let clip = selected else { return }
        do {
            try delete(clip.id)
            refresh()
        } catch {
            note("删除失败：" + error.localizedDescription, error: true)
        }
    }

    @objc private func applyDays() {
        let value = daysField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let days = Int(value), (1...3650).contains(days) else {
            note("请输入 1 至 3650 之间的整数天数。", error: true)
            window.makeFirstResponder(daysField)
            return
        }
        if days < getDays() {
            let warning = NSAlert()
            warning.messageText = "将历史保留期缩短为 \(days) 天？"
            warning.informativeText = "早于保留期限的记录会被清除，无法恢复。"
            warning.addButton(withTitle: "取消")
            warning.addButton(withTitle: "缩短保留期")
            warning.beginSheetModal(for: window) { [weak self] choice in
                guard let self else { return }
                if choice == .alertSecondButtonReturn { self.saveDays(days) }
                else { self.daysField.stringValue = String(self.getDays()) }
            }
        } else {
            saveDays(days)
        }
    }

    private func saveDays(_ days: Int) {
        do {
            try setDays(days)
            daysField.stringValue = String(getDays())
            refresh()
        } catch {
            daysField.stringValue = String(getDays())
            note("保存保留期限失败：" + error.localizedDescription, error: true)
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { clips.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard clips.indices.contains(row), let identifier = tableColumn?.identifier else { return nil }
        let field = tableView.makeView(withIdentifier: identifier, owner: self) as? NSTextField
            ?? NSTextField(labelWithString: "")
        field.identifier = identifier
        field.lineBreakMode = .byTruncatingTail
        field.maximumNumberOfLines = 1
        let clip = clips[row]
        if identifier.rawValue == "content" {
            // Bound rendering cost while keeping the complete text available to copy.
            let preview = String(clip.text.prefix(400))
            field.stringValue = preview.components(separatedBy: .newlines).joined(separator: " ↵ ")
        } else {
            field.stringValue = dateFormatter.string(from: clip.copiedAt)
        }
        return field
    }

    func tableViewSelectionDidChange(_ notification: Notification) { updateSelectionButtons() }

    func controlTextDidChange(_ notification: Notification) {
        guard (notification.object as? NSSearchField) === query else { return }
        load(limit: pageSize, preservingID: nil)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
        guard control === query, !textView.hasMarkedText() else { return false }
        switch command {
        case #selector(NSResponder.moveDown(_:)), #selector(NSResponder.moveUp(_:)):
            if !clips.isEmpty {
                let delta = command == #selector(NSResponder.moveDown(_:)) ? 1 : -1
                let row = min(clips.count - 1, max(0, table.selectedRow + delta))
                table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                table.scrollRowToVisible(row)
            }
        case #selector(NSResponder.insertNewline(_:)): acceptSelected()
        case #selector(NSResponder.cancelOperation(_:)): dismiss()
        default: return false
        }
        return true
    }
}
