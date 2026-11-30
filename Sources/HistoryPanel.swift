import AppKit

final class HistoryWindow: NSPanel {
    var pickResult: ((Int) -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if handleResultShortcut(event, foreground: NSApp.isActive && isKeyWindow, responder: firstResponder) { return true }
        return super.performKeyEquivalent(with: event)
    }

    func handleResultShortcut(_ event: NSEvent, foreground: Bool, responder: NSResponder?) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift, .function])
        guard event.type == .keyDown, modifiers == .command, foreground, attachedSheet == nil,
              event.window == nil || event.window === self,
              (responder as? NSTextView)?.hasMarkedText() != true,
              let key = event.charactersIgnoringModifiers, key.count == 1, "123456789".contains(key),
              let number = Int(key) else { return false }
        if !event.isARepeat { pickResult?(number - 1) }
        return true
    }
}

private final class HistoryTableView: NSTableView {
    var acceptSelection: (() -> Void)?
    var closePanel: (() -> Void)?
    var previewSelection: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 49 && event.modifierFlags.intersection([.shift, .command, .control, .option]).isEmpty {
            if !event.isARepeat { previewSelection?() }
            return
        }
        switch event.keyCode {
        case 36, 76: acceptSelection?()
        case 53: closePanel?()
        default: super.keyDown(with: event)
        }
    }
}

private enum HistoryPeriod: String, CaseIterable {
    case all = "全部日期", today = "今天", yesterday = "昨天", recent = "近7天", lastWeek = "上周", custom = "自定义日期"

    func bounds(from start: Date, through end: Date) -> (Date?, Date?) {
        var calendar = Calendar.autoupdatingCurrent
        calendar.firstWeekday = 2 // This Chinese UI uses Monday through Sunday for “上周”.
        let today = calendar.startOfDay(for: Date())
        func day(_ offset: Int, from date: Date) -> Date? {
            calendar.date(byAdding: .day, value: offset, to: date)
        }
        switch self {
        case .all: return (nil, nil)
        case .today: return (today, day(1, from: today))
        case .yesterday: return (day(-1, from: today), today)
        case .recent: return (day(-6, from: today), day(1, from: today))
        case .lastWeek:
            let thisMonday = calendar.dateInterval(of: .weekOfYear, for: today)?.start
            return (thisMonday.flatMap { day(-7, from: $0) }, thisMonday)
        case .custom: return (calendar.startOfDay(for: start), day(1, from: calendar.startOfDay(for: end)))
        }
    }
}

final class HistoryPanel: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    private let search: (String, HistoryFilter, Int, Int) throws -> [Clip]
    private let choose: (Clip) -> Void
    private let delete: (Int64) throws -> Void
    private let setFavorite: (Int64, Bool, String) throws -> Void
    private let preview = ClipPreview()
    private let loadContent: (Clip) throws -> ClipContent
    private let thumbnails: HistoryThumbnails?
    private let scope = NSSegmentedControl(labels: ["全部记录", "收藏夹"], trackingMode: .selectOne, target: nil, action: nil)
    private let periods = NSPopUpButton()
    private let kinds = NSPopUpButton()
    private let customDates = NSStackView()
    private let startDay = NSDatePicker()
    private let endDay = NSDatePicker()
    private let favoriteButton = NSButton(title: "收藏", target: nil, action: nil)
    private let rename = NSButton(title: "命名", target: nil, action: nil)
    private let previewButton = NSButton(title: "预览", target: nil, action: nil)
    private let getDays: () -> Int
    private let setDays: (Int) throws -> Void

    private let window = HistoryWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 610),
                                 styleMask: [.titled, .closable, .resizable],
                                 backing: .buffered, defer: false)
    private let query = NSSearchField()
    private let table = HistoryTableView()
    private let settingsSheet = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 464, height: 340),
                                        styleMask: [.titled], backing: .buffered, defer: false)
    private let settingsMessage = NSTextField(wrappingLabelWithString: "")
    private var rowTerms = SearchTerms("")
    private let daysField = NSTextField()
    private let more = NSButton(title: "显示更多", target: nil, action: nil)
    private let remove = NSButton(title: "删除所选", target: nil, action: nil)
    private let copyButton = NSButton(title: "复制所选", target: nil, action: nil)
    private let autoPaste = NSButton(checkboxWithTitle: "取用后粘贴到原输入框", target: nil, action: nil)
    private let autoPasteHelp = NSTextField(wrappingLabelWithString: "")
    private let autoPasteRow = NSStackView()
    private let pasteExplanation = "文字自动粘贴需要「辅助功能」权限。图片和文件请在目标应用按 ⌘V。"
    private var autoPasteEnabled: (() -> Bool)?
    private var changeAutoPaste: ((Bool) -> Void)?
    private var nextPasteHint: String?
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

    init(search: @escaping (String, HistoryFilter, Int, Int) throws -> [Clip],
         choose: @escaping (Clip) -> Void,
         delete: @escaping (Int64) throws -> Void,
         setFavorite: @escaping (Int64, Bool, String) throws -> Void,
         getDays: @escaping () -> Int,
         setDays: @escaping (Int) throws -> Void,
         loadContent: @escaping (Clip) throws -> ClipContent = { .text($0.text) },
         loadThumbnail: HistoryThumbnails.Load? = nil) {
        self.thumbnails = loadThumbnail.map(HistoryThumbnails.init)
        self.loadContent = loadContent
        self.search = search
        self.choose = choose
        self.delete = delete
        self.setFavorite = setFavorite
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

    func configureAutoPaste(enabled: @escaping () -> Bool, change: @escaping (Bool) -> Void) {
        autoPasteEnabled = enabled
        changeAutoPaste = change
        syncAutoPasteSetting()
        autoPasteRow.isHidden = false
    }

    // A failed paste must never bring this panel back over the original input field.
    func showPasteHint(_ message: String) {
        if settingsSheet.sheetParent != nil { settingsNote(message) }
        else if isVisible { note(message) }
        else { nextPasteHint = message }
    }

    private var selectionUsesAutoPaste: Bool {
        autoPaste.state == .on && selected?.kind != .image && selected?.kind != .files
    }

    private var chooseHint: String {
        let use = selectionUsesAutoPaste ? "粘贴" : "复制"
        return "↑↓ 选择   ↩ \(use)   列表中按空格预览"
    }

    private func syncAutoPasteSetting() {
        let enabled = autoPasteEnabled?() == true
        autoPaste.state = enabled ? .on : .off
        copyButton.title = selectionUsesAutoPaste ? "粘贴所选" : "复制所选"
    }

    @objc private func autoPasteChanged() {
        autoPasteHelp.stringValue = pasteExplanation
        changeAutoPaste?(autoPaste.state == .on)
        // The preference callback decides what to persist if authorization is unavailable.
        syncAutoPasteSetting()
        if !clips.isEmpty { note(chooseHint) }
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
        syncAutoPasteSetting()
        query.stringValue = ""
        daysField.stringValue = String(getDays())
        load(limit: pageSize, preservingID: nil)
        if let hint = nextPasteHint { note(hint); nextPasteHint = nil }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(query)
    }

    func dismiss() {
        finishRecording()
        if let nested = settingsSheet.attachedSheet { settingsSheet.endSheet(nested, returnCode: .cancel) }
        if settingsSheet.sheetParent === window { window.endSheet(settingsSheet) }
        preview.dismiss()
        table.enumerateAvailableRowViews { rowView, _ in
            (rowView.view(atColumn: 0) as? HistoryResultView)?.unbindThumbnail()
        }
        window.orderOut(nil)
    }

    func refresh() {
        guard isVisible else { return }
        load(limit: max(pageSize, clips.count), preservingID: selected?.id)
    }

    private func buildWindow() {
        window.title = "拾贴"
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 540, height: 384)
        window.backgroundColor = ShelfPalette.paper
        window.pickResult = { [weak self] row in
            guard let self, self.clips.indices.contains(row) else { return }
            self.table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            self.table.scrollRowToVisible(row)
            self.acceptSelected()
        }
        NotificationCenter.default.addObserver(self, selector: #selector(recordingFocusLost(_:)),
                                               name: NSWindow.willCloseNotification, object: window)
        NotificationCenter.default.addObserver(self, selector: #selector(recordingFocusLost(_:)),
                                               name: NSApplication.didResignActiveNotification, object: NSApp)
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        window.level = .floating
        window.hidesOnDeactivate = false

        query.placeholderString = "搜索内容、文件名或收藏名称"
        query.setAccessibilityLabel("搜索剪贴板历史")
        query.delegate = self
        query.sendsSearchStringImmediately = true
        query.controlSize = .large
        window.initialFirstResponder = query

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.backgroundColor = ShelfPalette.list
        scroll.wantsLayer = true
        scroll.layer?.cornerRadius = 10
        scroll.layer?.masksToBounds = true
        table.delegate = self
        table.dataSource = self
        table.backgroundColor = ShelfPalette.list
        table.headerView = nil
        table.intercellSpacing = .zero
        table.style = .plain
        table.rowHeight = 48
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.allowsColumnReordering = false
        table.allowsEmptySelection = true
        table.target = self
        table.doubleAction = #selector(acceptClickedRow)
        table.acceptSelection = { [weak self] in self?.acceptSelected() }
        table.previewSelection = { [weak self] in self?.previewSelected() }
        table.closePanel = { [weak self] in self?.dismiss() }
        let content = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("content"))
        content.title = "内容"
        content.width = 650
        content.resizingMask = .autoresizingMask
        table.addTableColumn(content)
        table.setAccessibilityLabel("剪贴板历史记录")
        scroll.documentView = table

        more.target = self
        more.action = #selector(loadMore)
        remove.target = self
        remove.action = #selector(removeSelected)
        copyButton.target = self
        copyButton.action = #selector(acceptSelected)
        favoriteButton.target = self
        favoriteButton.action = #selector(toggleFavorite)
        rename.target = self
        rename.action = #selector(renameFavorite)
        rename.toolTip = "添加或修改收藏名称"
        previewButton.target = self
        previewButton.action = #selector(previewSelected)
        previewButton.toolTip = "预览完整内容（列表中按空格）"
        for (button, title, symbol) in [(favoriteButton, "收藏", "star"), (rename, "命名收藏", "pencil"),
                                        (remove, "删除所选", "trash")] {
            button.title = ""
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            button.imagePosition = .imageOnly
            button.bezelStyle = .accessoryBarAction
            button.setAccessibilityLabel(title)
            button.toolTip = title
        }
        previewButton.bezelStyle = .rounded
        copyButton.bezelStyle = .rounded
        copyButton.contentTintColor = ShelfPalette.jade
        let items = NSStackView(views: [favoriteButton, rename, remove, more, NSView(), previewButton, copyButton])
        items.spacing = 8
        let preferences = NSButton(image: NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil)!,
                                   target: self, action: #selector(showSettings))
        preferences.identifier = .init("settings")
        preferences.bezelStyle = .accessoryBarAction
        preferences.setAccessibilityLabel("设置")
        preferences.toolTip = "设置"
        let searchRow = NSStackView(views: [query, preferences])
        query.setContentHuggingPriority(.defaultLow, for: .horizontal)
        query.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        searchRow.spacing = 10
        status.font = .preferredFont(forTextStyle: .footnote)
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingTail
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let root = ShelfPaperView()
        window.contentView = root
        let rows: [NSView] = [searchRow, buildFilters(), customDates, scroll, items, status]
        let stack = NSStackView(views: rows)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12)
        ])
        for view in rows { view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        scroll.setContentHuggingPriority(.defaultLow, for: .vertical)
        buildSettings()
    }

    private func buildSettings() {
        settingsSheet.title = "拾贴设置"
        settingsSheet.isReleasedWhenClosed = false
        settingsSheet.backgroundColor = ShelfPalette.paper
        daysField.alignment = .center
        daysField.setAccessibilityLabel("历史保留天数")
        daysField.target = self
        daysField.action = #selector(applyDays)
        daysField.widthAnchor.constraint(equalToConstant: 60).isActive = true
        let apply = NSButton(title: "应用", target: self, action: #selector(applyDays))
        let retention = NSStackView(views: [daysField, NSTextField(labelWithString: "天"), apply])

        let edit = NSButton(title: "更改快捷键", target: self, action: #selector(beginRecording))
        let reset = NSButton(title: "恢复默认", target: self, action: #selector(restoreShortcut))
        reset.toolTip = "恢复默认快捷键 " + ShortcutChord.standard.label
        shortcutLabel.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .medium)
        let shortcuts = NSStackView(views: [shortcutLabel, edit, reset])
        autoPaste.target = self
        autoPaste.action = #selector(autoPasteChanged)
        autoPaste.setAccessibilityHelp(pasteExplanation)
        autoPasteHelp.font = .preferredFont(forTextStyle: .footnote)
        autoPasteHelp.textColor = .secondaryLabelColor
        autoPasteHelp.stringValue = pasteExplanation
        autoPasteHelp.preferredMaxLayoutWidth = 408

        func section(_ title: String, in group: NSStackView, views: [NSView]) {
            let label = NSTextField(labelWithString: title)
            label.font = .systemFont(ofSize: 13, weight: .semibold)
            group.orientation = .vertical
            group.alignment = .leading
            group.spacing = 6
            ([label] + views).forEach(group.addArrangedSubview)
        }
        let history = NSStackView()
        section("普通记录保留时间", in: history, views: [retention])
        section("打开拾贴", in: shortcutRow, views: [shortcuts])
        section("取用记录", in: autoPasteRow, views: [autoPaste, autoPasteHelp])
        autoPasteRow.isHidden = true
        shortcutRow.isHidden = true
        let done = NSButton(title: "完成", target: self, action: #selector(closeSettings))
        done.keyEquivalent = "\u{1b}"
        let bottom = NSStackView(views: [settingsMessage, NSView(), done])
        settingsMessage.font = .preferredFont(forTextStyle: .footnote)
        settingsMessage.textColor = .secondaryLabelColor
        settingsMessage.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let stack = NSStackView(views: [history, shortcutRow, autoPasteRow, NSView(), bottom])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 15
        stack.translatesAutoresizingMaskIntoConstraints = false
        let root = ShelfPaperView()
        settingsSheet.contentView = root
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 20),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 22),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -22),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),
            bottom.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
    }

    @objc private func showSettings() {
        guard window.attachedSheet == nil else { return }
        daysField.stringValue = String(getDays())
        if let currentShortcut { shortcutLabel.stringValue = currentShortcut() }
        syncAutoPasteSetting()
        settingsNote("")
        window.beginSheet(settingsSheet) { [weak self] _ in
            guard let self, self.window.isVisible else { return }
            self.window.makeFirstResponder(self.query)
        }
    }

    @objc private func closeSettings() { window.endSheet(settingsSheet) }

    private func settingsNote(_ text: String, error: Bool = false) {
        settingsMessage.stringValue = text
        settingsMessage.textColor = error ? .systemRed : .secondaryLabelColor
    }

    private func buildFilters() -> NSStackView {
        scope.selectedSegment = 0
        scope.setAccessibilityLabel("记录范围")
        scope.target = self
        scope.action = #selector(filtersChanged)
        periods.addItems(withTitles: HistoryPeriod.allCases.map(\.rawValue))
        periods.toolTip = "近7天包含今天。上周从周一到周日。"
        kinds.addItems(withTitles: ["全部类型", "文本", "链接", "图片", "文件"])
        periods.setAccessibilityLabel("日期范围")
        kinds.setAccessibilityLabel("内容类型")
        for menu in [periods, kinds] {
            menu.target = self
            menu.action = #selector(filtersChanged)
        }
        let filters = NSStackView(views: [scope, NSView(), periods, kinds])
        filters.spacing = 8

        for (picker, label) in [(startDay, "开始日期"), (endDay, "结束日期")] {
            picker.datePickerStyle = .textFieldAndStepper
            picker.datePickerElements = .yearMonthDay
            picker.locale = Locale(identifier: "zh_CN")
            picker.dateValue = Date()
            picker.setAccessibilityLabel(label)
            picker.target = self
            picker.action = #selector(customDateChanged(_:))
        }
        for view in [NSTextField(labelWithString: "从"), startDay, NSTextField(labelWithString: "至"), endDay, NSView()] {
            customDates.addArrangedSubview(view)
        }
        customDates.spacing = 6
        customDates.isHidden = true
        return filters
    }

    private var period: HistoryPeriod {
        periods.titleOfSelectedItem.flatMap(HistoryPeriod.init(rawValue:)) ?? .all
    }

    private var filter: HistoryFilter {
        let (start, end) = period.bounds(from: startDay.dateValue, through: endDay.dateValue)
        let kind: ClipKind
        switch kinds.indexOfSelectedItem {
        case 1: kind = .text
        case 2: kind = .link
        case 3: kind = .image
        case 4: kind = .files
        default: kind = .all
        }
        return HistoryFilter(start: start, end: end, favoritesOnly: scope.selectedSegment == 1, kind: kind)
    }

    @objc private func filtersChanged() {
        customDates.isHidden = period != .custom
        load(limit: pageSize, preservingID: nil)
    }

    @objc private func customDateChanged(_ sender: NSDatePicker) {
        if Calendar.current.compare(startDay.dateValue, to: endDay.dateValue, toGranularity: .day) == .orderedDescending {
            if sender === startDay { endDay.dateValue = startDay.dateValue }
            else { startDay.dateValue = endDay.dateValue }
        }
        filtersChanged()
    }

    @objc private func beginRecording() {
        guard recordingAlert == nil, settingsSheet.attachedSheet == nil, changeShortcut != nil else { return }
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
        alert.beginSheetModal(for: settingsSheet) { [weak self, weak alert] _ in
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
        if let parent = sheet.sheetParent { parent.endSheet(sheet) }
    }

    @objc private func restoreShortcut() {
        do { try applyShortcut(.standard) }
        catch { settingsNote(error.localizedDescription, error: true) }
    }

    private func applyShortcut(_ chord: ShortcutChord) throws {
        guard let changeShortcut else { return }
        try changeShortcut(chord)
        shortcutLabel.stringValue = currentShortcut?() ?? chord.label
        settingsNote("全局快捷键已设为 " + shortcutLabel.stringValue)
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
        copyButton.title = selectionUsesAutoPaste ? "粘贴所选" : "复制所选"
        previewButton.isEnabled = selected != nil
        favoriteButton.isEnabled = selected != nil
        let favorite = selected?.isFavorite == true
        let actionTitle = favorite ? "取消收藏" : "收藏"
        favoriteButton.image = NSImage(systemSymbolName: favorite ? "star.fill" : "star", accessibilityDescription: nil)
        favoriteButton.contentTintColor = favorite ? ShelfPalette.jade : nil
        favoriteButton.toolTip = actionTitle
        favoriteButton.setAccessibilityLabel(actionTitle)
        rename.isEnabled = selected?.isFavorite == true
    }

    private func note(_ message: String, error: Bool = false) {
        status.textColor = error ? .systemRed : .secondaryLabelColor
        status.stringValue = message
        status.toolTip = message
    }

    private func load(limit: Int, preservingID: Int64?) {
        do {
            // Fetch one extra item so the last page has no redundant “more” button.
            let previousRow = table.selectedRow
            let results = try search(query.stringValue, filter, limit + 1, 0)
            clips = Array(results.prefix(limit))
            rowTerms = SearchTerms(query.stringValue)
            canLoadMore = results.count > limit
            let row = preservingID.flatMap { id in clips.firstIndex { $0.id == id } }
                ?? (preservingID == nil ? 0 : min(max(0, previousRow), clips.count - 1))
            table.reloadData()
            if clips.indices.contains(row) {
                table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                if preservingID == nil { table.scrollRowToVisible(row) }
            }
            if clips.isEmpty {
                if !query.stringValue.isEmpty || period != .all || kinds.indexOfSelectedItem != 0 {
                    note("没有找到匹配的记录。")
                } else if scope.selectedSegment == 1 {
                    note("收藏夹为空。在「全部记录」中选中一条记录，点击「收藏」。")
                } else {
                    note("还没有记录。复制文字、图片或文件后，就能在这里找到。")
                }
            } else {
                note(chooseHint)
            }
        } catch {
            clips.removeAll()
            canLoadMore = false
            table.reloadData()
            note("读取历史失败：" + error.localizedDescription, error: true)
        }
        more.isHidden = !canLoadMore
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

    @objc private func previewSelected() {
        guard let clip = selected, window.attachedSheet == nil else { return }
        do { try preview.show(loadContent(clip), query: query.stringValue, from: window) }
        catch { note(error.localizedDescription, error: true) }
    }

    @objc private func toggleFavorite() {
        guard let clip = selected else { return }
        updateFavorite(id: clip.id, favorite: !clip.isFavorite, name: "")
    }

    @objc private func renameFavorite() {
        guard let clip = selected, clip.isFavorite, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = "收藏名称"
        alert.informativeText = "可以按名称搜索这条收藏，留空则显示原始标题。"
        let name = NSTextField(string: clip.favoriteName)
        name.frame = NSRect(x: 0, y: 0, width: 300, height: 24)
        name.setAccessibilityLabel("收藏名称")
        alert.accessoryView = name
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "取消")
        alert.window.initialFirstResponder = name
        alert.beginSheetModal(for: window) { [weak self] choice in
            guard choice == .alertFirstButtonReturn else { return }
            self?.updateFavorite(id: clip.id, favorite: true,
                                 name: name.stringValue.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    private func updateFavorite(id: Int64, favorite: Bool, name: String) {
        do {
            try setFavorite(id, favorite, name)
            refresh()
        } catch {
            note("更新收藏失败：" + error.localizedDescription, error: true)
        }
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
            settingsNote("请输入 1 至 3650 之间的整数天数。", error: true)
            settingsSheet.makeFirstResponder(daysField)
            return
        }
        if days < getDays() {
            let warning = NSAlert()
            warning.messageText = "将历史保留期缩短为 \(days) 天？"
            warning.informativeText = "早于保留期限的未收藏记录会被清除，无法恢复。收藏会继续保留。"
            warning.addButton(withTitle: "取消")
            warning.addButton(withTitle: "缩短保留期")
            warning.beginSheetModal(for: settingsSheet) { [weak self] choice in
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
            settingsNote("已保存保留时间。")
            refresh()
        } catch {
            daysField.stringValue = String(getDays())
            settingsNote("保存保留期限失败：" + error.localizedDescription, error: true)
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { clips.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard clips.indices.contains(row), let identifier = tableColumn?.identifier else { return nil }
        let cell = tableView.makeView(withIdentifier: identifier, owner: self) as? HistoryResultView
            ?? HistoryResultView(frame: .zero)
        cell.identifier = identifier
        let clip = clips[row]
        cell.display(rowTerms.row(text: clip.text, alias: clip.favoriteName), favorite: clip.isFavorite,
                     date: dateFormatter.string(from: clip.copiedAt), number: row < 9 ? row + 1 : nil, symbol: clip.kind.symbol,
                     imageID: clip.kind == .image ? clip.id : nil, thumbnails: thumbnails)
        return cell
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        HistoryResultRowView()
    }

    func tableView(_ tableView: NSTableView, didRemove rowView: NSTableRowView, forRow row: Int) {
        (rowView.view(atColumn: 0) as? HistoryResultView)?.unbindThumbnail()
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        updateSelectionButtons()
        if selected != nil { note(chooseHint) }
    }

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
        case #selector(NSResponder.insertTab(_:)):
            guard selected != nil else { return false }
            window.makeFirstResponder(table)
            table.scrollRowToVisible(table.selectedRow)
        case #selector(NSResponder.insertNewline(_:)): acceptSelected()
        case #selector(NSResponder.cancelOperation(_:)): dismiss()
        default: return false
        }
        return true
    }
}
