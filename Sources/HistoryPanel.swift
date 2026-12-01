import AppKit

final class HistoryWindow: NSPanel {
    var pickResult: ((Int) -> Void)?
    var copyNext: (() -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown, event.modifierFlags.intersection([.command, .shift, .option, .control]) == [.command, .shift],
           event.charactersIgnoringModifiers?.lowercased() == "n", attachedSheet == nil, isKeyWindow,
           (firstResponder as? NSTextView)?.hasMarkedText() != true, let copyNext {
            if !event.isARepeat { copyNext() }
            return true
        }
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
    private let syncClipboard: () -> Bool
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
    private let settingsSheet = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 510, height: 560),
                                        styleMask: [.titled], backing: .buffered, defer: false)
    private let settingsMessage = NSTextField(wrappingLabelWithString: "")
    private let limitMenu = NSPopUpButton()
    private let usageLabel = NSTextField(labelWithString: "—")
    private let imageUsageLabel = NSTextField(labelWithString: "—")
    private let usageNote = SettingsLayout.caption("")
    private let queueHelp = SettingsLayout.caption("")
    private let settingsScroll = NSScrollView()
    private static let limits: [Int64] = [0, 100 << 20, 500 << 20, 1 << 30, 5 << 30]
    private var savingLimit = false
    private var getUsage: (() throws -> StorageUsage)?
    private var setLimit: ((Int64) throws -> Void)?
    private var recognizedText: ((Int64) throws -> String?)?
    private var copyText: ((String) throws -> Void)?
    private let queueControl = NSPopUpButton(frame: .zero, pullsDown: true)
    private var queue: PasteQueue?
    private var queueAction: ((QueueAction) -> Void)?
    private var queuePaused: (() -> Bool)?
    private var queueShortcut: (() -> String?)?
    private var rowTerms = SearchTerms("")
    private let daysField = NSTextField()
    private let more = NSButton(title: "显示更多", target: nil, action: nil)
    private let collapse = NSButton(title: "收起", target: nil, action: nil)
    private let backToTop = NSButton(title: "回到顶部", target: nil, action: nil)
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
    private var explicitlyExpanded = false
    private var didPosition = false

    init(search: @escaping (String, HistoryFilter, Int, Int) throws -> [Clip],
         choose: @escaping (Clip) -> Void,
         delete: @escaping (Int64) throws -> Void,
         setFavorite: @escaping (Int64, Bool, String) throws -> Void,
         getDays: @escaping () -> Int,
         setDays: @escaping (Int) throws -> Void,
         loadContent: @escaping (Clip) throws -> ClipContent = { .text($0.text) },
         loadThumbnail: HistoryThumbnails.Load? = nil, syncClipboard: @escaping () -> Bool = { true }) {
        self.syncClipboard = syncClipboard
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

    func configureStorage(read: @escaping () throws -> StorageUsage, set: @escaping (Int64) throws -> Void) {
        getUsage = read
        setLimit = set
    }

    func configureRecognition(read: @escaping (Int64) throws -> String?, copy: @escaping (String) throws -> Void) {
        recognizedText = read
        copyText = copy
    }

    func configureQueue(_ queue: PasteQueue, paused: @escaping () -> Bool,
                        shortcut: @escaping () -> String?, action: @escaping (QueueAction) -> Void) {
        self.queue = queue
        queuePaused = paused
        queueShortcut = shortcut
        queueAction = action
        queueControl.isHidden = false
        refreshQueue()
    }

    var allowsQueueShortcut: Bool { window.attachedSheet == nil && recordingAlert == nil }

    func refreshQueue() {
        guard let queue else { return }
        window.copyNext = queue.phase == .ready ? { [weak self] in self?.queueAction?(.next) } : nil
        queueControl.removeAllItems()
        queueControl.addItem(withTitle: queue.progress)
        queueControl.item(at: 0)?.image = NSImage(systemSymbolName: "square.stack", accessibilityDescription: nil)
        queueControl.menu?.autoenablesItems = false
        for (title, action, enabled) in queue.actions(paused: queuePaused?() == true) {
            let item = NSMenuItem(title: title, action: #selector(queueMenuAction(_:)), keyEquivalent: "")
            item.target = self
            item.tag = action.rawValue
            item.isEnabled = enabled
            queueControl.menu?.addItem(item)
        }
        let binding = queueShortcut?()
        queueControl.toolTip = queue.phase == .ready ? "复制下一条：\(binding ?? "面板中按 ⇧⌘N")，然后按 ⌘V。" : "按复制先后顺序收集并取用多条记录"
        queueHelp.stringValue = "收集多条内容后，依次复制到目标应用并按 ⌘V。" +
            (binding.map { "队列就绪时可按 \($0) 复制下一条。" } ?? "在面板中按 ⇧⌘N 可复制下一条。")
    }

    @objc private func queueMenuAction(_ sender: NSMenuItem) {
        if let action = QueueAction(rawValue: sender.tag) { queueAction?(action) }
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
        let current = syncClipboard()
        if !didPosition {
            window.center()
            didPosition = true
        }
        if let currentShortcut { shortcutLabel.stringValue = currentShortcut() }
        syncAutoPasteSetting()
        query.stringValue = ""
        daysField.stringValue = String(getDays())
        showFirstPage()
        if let hint = nextPasteHint { note(hint); nextPasteHint = nil }
        else if !current { note("正在等待新复制的内容。") }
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

    func refresh(afterCopy copiedID: Int64? = nil) {
        guard isVisible, !savingLimit else { return }
        preview.refreshRecognition()
        if settingsSheet.sheetParent != nil { refreshStorage() }

        let top = table.visibleRect.minY
        let atTop = top <= 0.5
        let followLatest = copiedID != nil && atTop && table.selectedRow <= 0 && window.attachedSheet == nil
        let first = table.rows(in: table.visibleRect).location
        var anchor: (id: Int64, inset: CGFloat)?
        if !atTop && clips.indices.contains(first) {
            // The visible row itself can be copied to the top. Anchor to an
            // adjacent row in that case so an older reading position stays put.
            let neighbor = first + 1 < clips.count ? first + 1 : max(0, first - 1)
            let index = clips[first].id == copiedID ? neighbor : first
            if clips[index].id != copiedID {
                anchor = (clips[index].id, top - table.rect(ofRow: index).minY)
            }
        }
        var limit = max(pageSize, clips.count)
        if copiedID != nil && canLoadMore && table.selectedRow == clips.count - 1 { limit += 1 }
        load(limit: limit, preservingID: followLatest ? nil : selected?.id)
        if let anchor, let index = clips.firstIndex(where: { $0.id == anchor.id }) {
            table.scroll(NSPoint(x: 0, y: table.rect(ofRow: index).minY + anchor.inset))
        } else if atTop && !clips.isEmpty {
            table.scrollRowToVisible(0)
        }
    }

    private func buildWindow() {
        window.title = "拾贴"
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 540, height: 384)
        window.backgroundColor = ShelfPalette.paper
        window.pickResult = { [weak self] row in
            guard let self else { return }
            guard self.checkLatestCopy() else { return }
            guard self.clips.indices.contains(row) else { return }
            self.table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            self.table.scrollRowToVisible(row)
            self.choose(self.clips[row])
        }
        NotificationCenter.default.addObserver(self, selector: #selector(recordingFocusLost(_:)),
                                               name: NSWindow.willCloseNotification, object: window)
        NotificationCenter.default.addObserver(self, selector: #selector(recordingFocusLost(_:)),
                                               name: NSApplication.didResignActiveNotification, object: NSApp)
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        window.level = .floating
        window.hidesOnDeactivate = false

        query.placeholderString = "搜索内容、图中文字、文件名或收藏名称"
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
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(updateTopButton(_:)),
                                               name: NSView.boundsDidChangeNotification, object: scroll.contentView)

        more.target = self
        more.action = #selector(loadMore)
        collapse.target = self
        collapse.action = #selector(collapsePages)
        collapse.toolTip = "收起已展开的记录，回到前 80 条"
        backToTop.target = self
        backToTop.action = #selector(returnToTop)
        backToTop.image = NSImage(systemSymbolName: "arrow.up", accessibilityDescription: nil)
        backToTop.imagePosition = .imageOnly
        backToTop.controlSize = .small
        backToTop.bezelStyle = .rounded
        backToTop.widthAnchor.constraint(equalToConstant: 30).isActive = true
        backToTop.setAccessibilityLabel("回到顶部")
        backToTop.toolTip = "回到顶部并选中第一条记录"
        backToTop.isHidden = true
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
        let items = NSStackView(views: [favoriteButton, rename, remove, more, collapse, NSView(), previewButton, copyButton])
        items.spacing = 8
        let preferences = NSButton(image: NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil)!,
                                   target: self, action: #selector(showSettings))
        preferences.identifier = .init("settings")
        preferences.bezelStyle = .accessoryBarAction
        preferences.setAccessibilityLabel("设置")
        preferences.toolTip = "设置"
        queueControl.isHidden = true
        queueControl.bezelStyle = .accessoryBarAction
        queueControl.setAccessibilityLabel("连续粘贴")
        let searchRow = NSStackView(views: [query, queueControl, preferences])
        query.setContentHuggingPriority(.defaultLow, for: .horizontal)
        query.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        searchRow.spacing = 10
        status.font = .preferredFont(forTextStyle: .footnote)
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingTail
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let root = ShelfPaperView()
        window.contentView = root
        let statusRow = NSStackView(views: [status, NSView(), backToTop])
        // Reserve the button's height even while hidden so scrolling never resizes the list.
        statusRow.heightAnchor.constraint(greaterThanOrEqualToConstant: max(22, backToTop.fittingSize.height)).isActive = true
        let rows: [NSView] = [searchRow, buildFilters(), customDates, scroll, items, statusRow]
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
        let retention = SettingsLayout.row("普通记录保留", [daysField, NSTextField(labelWithString: "天"), apply])

        limitMenu.addItems(withTitles: ["不限", "100 MiB", "500 MiB", "1 GiB", "5 GiB"])
        limitMenu.setAccessibilityLabel("历史容量上限")
        limitMenu.target = self
        limitMenu.action = #selector(capacityChanged)
        let capacity = SettingsLayout.row("容量上限", [limitMenu])
        let amounts = NSStackView(views: [SettingsLayout.value("历史内容总量", usageLabel),
                                          SettingsLayout.value("其中图片", imageUsageLabel)])
        amounts.distribution = .fillEqually
        amounts.spacing = 12
        let storage = SettingsLayout.card("历史与存储", symbol: "internaldrive", contents: [
            amounts, retention, capacity, usageNote
        ])
        let edit = NSButton(title: "更改快捷键", target: self, action: #selector(beginRecording))
        let reset = NSButton(title: "恢复默认", target: self, action: #selector(restoreShortcut))
        reset.toolTip = "恢复默认快捷键 " + ShortcutChord.standard.label
        shortcutLabel.font = .monospacedSystemFont(ofSize: 12, weight: .medium)
        let shortcuts = SettingsLayout.row("打开面板", [shortcutLabel, edit, reset])
        shortcutRow.addArrangedSubview(shortcuts)
        shortcuts.widthAnchor.constraint(equalTo: shortcutRow.widthAnchor).isActive = true
        autoPaste.target = self
        autoPaste.action = #selector(autoPasteChanged)
        autoPaste.setAccessibilityHelp(pasteExplanation)
        autoPasteHelp.stringValue = pasteExplanation
        autoPasteHelp.font = .systemFont(ofSize: 11.5)
        autoPasteHelp.textColor = .secondaryLabelColor
        autoPasteHelp.preferredMaxLayoutWidth = 427
        autoPasteRow.orientation = .vertical
        autoPasteRow.alignment = .leading
        autoPasteRow.spacing = 3
        autoPasteRow.addArrangedSubview(autoPaste)
        autoPasteRow.addArrangedSubview(autoPasteHelp)
        autoPasteHelp.widthAnchor.constraint(equalTo: autoPasteRow.widthAnchor).isActive = true
        autoPasteRow.isHidden = true
        shortcutRow.isHidden = true
        let queueCaption = NSTextField(labelWithString: "连续粘贴")
        let queueSection = NSStackView(views: [queueCaption, queueHelp])
        queueSection.orientation = .vertical
        queueSection.alignment = .leading
        queueSection.spacing = 3
        queueHelp.widthAnchor.constraint(equalTo: queueSection.widthAnchor).isActive = true
        let bindings = SettingsLayout.card("快捷键与粘贴", symbol: "keyboard", contents: [
            shortcutRow, autoPasteRow, queueSection
        ])
        let local = SettingsLayout.card("图片文字识别", symbol: "text.viewfinder", contents: [
            SettingsLayout.caption("自动在本机识别图片中的中英文。可直接搜索图中文字，或在图片预览中复制。")
        ])
        let cards = NSStackView(views: [storage, bindings, local])
        cards.orientation = .vertical
        cards.alignment = .leading
        cards.spacing = 10
        cards.translatesAutoresizingMaskIntoConstraints = false
        [storage, bindings, local].forEach { $0.widthAnchor.constraint(equalTo: cards.widthAnchor).isActive = true }
        let document = SettingsDocument()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(cards)
        settingsScroll.drawsBackground = false
        settingsScroll.borderType = .noBorder
        settingsScroll.hasVerticalScroller = true
        settingsScroll.autohidesScrollers = true
        settingsScroll.documentView = document
        let heading = NSTextField(labelWithString: "拾贴设置")
        heading.font = .systemFont(ofSize: 21, weight: .semibold)
        settingsMessage.font = .systemFont(ofSize: 11.5)
        settingsMessage.textColor = .secondaryLabelColor
        settingsMessage.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let done = NSButton(title: "完成", target: self, action: #selector(closeSettings))
        done.keyEquivalent = "\u{1b}"
        let footer = NSStackView(views: [settingsMessage, NSView(), done])
        let root = ShelfPaperView()
        settingsSheet.contentView = root
        for view in [heading, settingsScroll, footer] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
        }
        NSLayoutConstraint.activate([
            heading.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            heading.topAnchor.constraint(equalTo: root.topAnchor, constant: 14),
            settingsScroll.topAnchor.constraint(equalTo: heading.bottomAnchor, constant: 12),
            settingsScroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            settingsScroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            settingsScroll.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -8),
            document.widthAnchor.constraint(equalTo: settingsScroll.contentView.widthAnchor),
            cards.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 2),
            cards.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -2),
            cards.topAnchor.constraint(equalTo: document.topAnchor, constant: 1),
            cards.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -2),
            footer.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            footer.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            footer.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12)
        ])
        settingsSheet.autorecalculatesKeyViewLoop = true
    }

    private func refreshStorage() {
        usageNote.stringValue = "达到上限时，先清理最早的未收藏记录。收藏始终保留。"
        guard !savingLimit, let getUsage else { limitMenu.isEnabled = false; return }
        do {
            let usage = try getUsage()
            usageLabel.stringValue = SettingsLayout.byteCount(usage.totalBytes)
            imageUsageLabel.stringValue = SettingsLayout.byteCount(usage.imageBytes)
            if let index = Self.limits.firstIndex(of: usage.limitBytes) { limitMenu.selectItem(at: index) }
            if usage.limitBytes > 0 && usage.totalBytes > usage.limitBytes {
                usageNote.stringValue = "收藏占用已超过上限。收藏将继续保留。"
            }
            limitMenu.isEnabled = setLimit != nil
        } catch {
            usageLabel.stringValue = "—"
            imageUsageLabel.stringValue = "—"
            limitMenu.isEnabled = false
            settingsNote(error.localizedDescription, error: true)
        }
    }

    @objc private func capacityChanged() {
        guard !savingLimit, let getUsage, let setLimit, Self.limits.indices.contains(limitMenu.indexOfSelectedItem) else { return }
        let limit = Self.limits[limitMenu.indexOfSelectedItem]
        func save() {
            savingLimit = true
            limitMenu.isEnabled = false
            settingsNote("正在应用上限并整理历史…")
            DispatchQueue.global(qos: .userInitiated).async {
                let result = Result { try setLimit(limit) }
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.savingLimit = false
                    switch result {
                    case .success: self.settingsNote("已保存容量上限。")
                    case .failure(let error): self.settingsNote(error.localizedDescription, error: true)
                    }
                    self.refreshStorage()
                    self.refresh()
                }
            }
        }
        do {
            let usage = try getUsage()
            guard limit != usage.limitBytes else { return }
            if limit > 0 && limit < usage.totalBytes {
                let warning = NSAlert()
                warning.messageText = "将容量上限设为 \(SettingsLayout.byteCount(limit))？"
                warning.informativeText = "将清理最早的未收藏记录，已清理的记录无法恢复。收藏会保留。"
                warning.addButton(withTitle: "取消")
                warning.addButton(withTitle: "应用上限")
                warning.beginSheetModal(for: settingsSheet) { [weak self] choice in
                    if choice == .alertSecondButtonReturn { save() } else { self?.refreshStorage() }
                }
            } else { save() }
        } catch { settingsNote(error.localizedDescription, error: true); refreshStorage() }
    }

    @objc private func showSettings() {
        guard window.attachedSheet == nil else { return }
        daysField.stringValue = String(getDays())
        if let currentShortcut { shortcutLabel.stringValue = currentShortcut() }
        syncAutoPasteSetting()
        settingsNote("")
        refreshStorage()
        refreshQueue()
        let available = (window.screen ?? NSScreen.main)?.visibleFrame.size ?? NSSize(width: 700, height: 700)
        settingsSheet.setContentSize(.init(width: min(510, available.width - 32), height: min(555, available.height - 84)))
        settingsScroll.contentView.scroll(to: .zero)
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
        showFirstPage()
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
        collapse.isHidden = !explicitlyExpanded
        updateTopButton()
        updateSelectionButtons()
    }

    @objc private func loadMore() {
        guard canLoadMore else { return }
        let firstNewRow = clips.count
        load(limit: firstNewRow + pageSize, preservingID: selected?.id)
        if clips.indices.contains(firstNewRow) {
            explicitlyExpanded = true
            collapse.isHidden = false
            table.selectRowIndexes(IndexSet(integer: firstNewRow), byExtendingSelection: false)
            table.scrollRowToVisible(firstNewRow)
            window.makeFirstResponder(table)
        }
    }

    private func showFirstPage() {
        explicitlyExpanded = false
        load(limit: pageSize, preservingID: nil)
    }

    @objc private func collapsePages() {
        showFirstPage()
        window.makeFirstResponder(table)
    }

    @objc private func returnToTop() {
        guard !clips.isEmpty else { return }
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        table.scrollRowToVisible(0)
        window.makeFirstResponder(table)
    }

    @objc private func updateTopButton(_ notification: Notification? = nil) {
        backToTop.isHidden = clips.isEmpty || table.visibleRect.minY <= 0.5
    }

    private func checkLatestCopy() -> Bool {
        guard syncClipboard() else { note("新复制的内容尚未就绪，请再试一次。"); return false }
        return true
    }

    @objc private func acceptSelected() {
        guard checkLatestCopy() else { return }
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
        let read: (() throws -> String?)? = recognizedText.map { getter in { try getter(clip.id) } }
        do { try preview.show(loadContent(clip), query: query.stringValue, from: window,
                              recognized: read, copyText: copyText) }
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
        cell.display(rowTerms.row(text: rowTerms.words.isEmpty ? clip.text : clip.searchText, alias: clip.favoriteName), favorite: clip.isFavorite,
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
        showFirstPage()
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
