import AppKit
import ApplicationServices
import OSLog

private final class ShelfApp: NSObject, NSApplicationDelegate {
    private var store: HistoryStore!
    private var panel: HistoryPanel!
    private var capture: ClipboardCapture!
    private var imageIndex: ImageTextIndex!
    private let pasteQueue = PasteQueue()
    private var nextShortcut: HistoryShortcut?
    private var nextBinding: ShortcutChord?
    private var shortcut: HistoryShortcut?
    private var selectedChord = ShortcutChord.load(from: .standard)
    private var shortcutLabel: String {
        shortcut == nil ? "未启用（\(selectedChord.label)）" : selectedChord.label
    }
    private var statusItem: NSStatusItem?
    private let autoPaste = AutoPaste()
    private var autoPasteEnabled: Bool { prefs.bool(forKey: "AutoPasteEnabled") }
    private var previousApp: NSRunningApplication?
    private var cleanupTimer: Timer?
    private var paused = false
    private var storageError: String?
    private let prefs = UserDefaults.standard
    private var retentionDays: Int {
        let saved = prefs.integer(forKey: "RetentionDays")
        return (1...3650).contains(saved) ? saved : 30
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        do {
            let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                       appropriateFor: nil, create: true)
            store = try HistoryStore(url: support.appendingPathComponent("ClipboardShelf/history.sqlite"))
            try prune(days: retentionDays)
        } catch {
            showError("无法打开剪贴板历史", error.localizedDescription)
            NSApp.terminate(nil)
            return
        }

        capture = ClipboardCapture(onIssue: { [weak self] error in
            self?.panel.showPasteHint(error.localizedDescription)
        }) { [weak self] content in
            guard let self else { return }
            do {
                let id = try self.store.record(content)
                self.pasteQueue.append(id)
                if case .image = content { self.imageIndex.start() }
                self.panel.refresh(afterCopy: id)
                if self.pasteQueue.phase == .collecting { self.syncQueue() }
            } catch { self.reportStorageError(error); throw error }
        }
        panel = HistoryPanel(search: { [unowned self] query, filter, limit, offset in
            try store.search(query, filter: filter, limit: limit, offset: offset)
        }, choose: { [weak self] clip in
            self?.select(clip)
        }, delete: { [unowned self] id in
            try store.delete(id: id)
        }, setFavorite: { [unowned self] id, favorite, name in
            try store.setFavorite(id: id, favorite: favorite, name: name)
            if !favorite { try prune(days: retentionDays) }
        }, getDays: { [unowned self] in retentionDays }, setDays: { [unowned self] days in
            try prune(days: days)
            prefs.set(days, forKey: "RetentionDays")
        }, loadContent: store.content, loadThumbnail: store.thumbnail, syncClipboard: capture.captureChange)
        imageIndex = ImageTextIndex(store: store) { [weak self] in self?.panel.refresh() }
        panel.configureStorage(read: store.storageUsage, set: store.setStorageLimit)
        panel.configureRecognition(read: store.recognizedText, copy: { [unowned self] text in
            _ = try capture.copy(.text(text))
        })
        panel.configureQueue(pasteQueue, paused: { [unowned self] in paused },
                             shortcut: { [unowned self] in
                                 if pasteQueue.phase == .ready { return nextBinding?.label }
                                 return selectedChord.queueChord?.label
                             },
                             action: { [weak self] action in self?.performQueue(action) })
        makeMenuBar()
        let didRegister = registerShortcut(selectedChord)
        Logger(subsystem: "local.clipboardshelf.mac", category: "shortcut").notice("Global shortcut registered: \(didRegister, privacy: .public)")
        panel.configureShortcut(current: { [unowned self] in shortcutLabel },
                                change: { [unowned self] chord in
            guard registerShortcut(chord) else {
                throw NSError(domain: "local.clipboardshelf.shortcut", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "macOS 无法注册 \(chord.label)，请换一个组合。"
                ])
            }
            chord.save(to: prefs)
            refreshStatus()
        })
        panel.configureAutoPaste(enabled: { [unowned self] in autoPasteEnabled }, change: { [unowned self] enabled in
            prefs.set(enabled, forKey: "AutoPasteEnabled")
            autoPaste.cancel()
            guard enabled else { return }
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            if !AXIsProcessTrustedWithOptions(options) {
                panel.showPasteHint("请在系统设置的「隐私与安全性 → 辅助功能」中允许拾贴。授权前可按 ⌘V 粘贴。")
            }
        })
        paused = prefs.bool(forKey: "Paused")
        if !paused { capture.start() }
        imageIndex.start()
        syncQueue()
        let timer = Timer(timeInterval: 60, target: self, selector: #selector(cleanup), userInfo: nil, repeats: true)
        timer.tolerance = 5
        RunLoop.main.add(timer, forMode: .common)
        cleanupTimer = timer
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(cleanup),
                                        name: NSWorkspace.didWakeNotification, object: nil)
        openHistory()
    }

    private func registerShortcut(_ chord: ShortcutChord) -> Bool {
        if shortcut != nil && chord == selectedChord { return true }
        // A temporary queue binding must yield when the user selects it as their history shortcut.
        if nextBinding == chord { nextShortcut = nil; nextBinding = nil }
        guard let candidate = HistoryShortcut(chord: chord, action: { [weak self] in
            guard let self, !self.panel.keepCurrentShortcutIfRecording() else { return }
            self.togglePanel()
        }) else { syncQueue(); return false }

        // Keep the working binding until macOS accepts its replacement.
        shortcut = candidate
        selectedChord = chord
        syncQueue()
        return true
    }

    private func syncQueue() {
        let desired = pasteQueue.phase == .ready && shortcut != nil ? selectedChord.queueChord : nil
        if nextBinding != desired {
            nextShortcut = nil
            nextBinding = nil
            if let desired, let registered = HistoryShortcut(chord: desired, action: { [weak self] in
                guard let self, self.panel.allowsQueueShortcut else { return }
                self.performQueue(.next)
            }) {
                nextShortcut = registered
                nextBinding = desired
            }
        }
        panel.refreshQueue()
        refreshStatus()
    }

    private func performQueue(_ action: QueueAction) {
        switch action {
        case .start:
            guard !paused, pasteQueue.phase == .idle else { return }
            guard capture.captureChange() else {
                panel.showPasteHint("上一条复制尚未就绪，请再开始收集。"); return
            }
            pasteQueue.start()
            panel.showPasteHint("已开始收集。复制所需内容后，选择「结束并复制第一条」。")
            if panel.isVisible && NSApp.isActive { panel.dismiss(); restoreFocus() }
        case .finish:
            guard pasteQueue.phase == .collecting else { return }
            guard capture.captureChange() else {
                panel.showPasteHint("正在等待最后一条复制，请再结束收集。"); return
            }
            pasteQueue.finish()
            if pasteQueue.phase == .ready { performQueue(.next); return }
            panel.showPasteHint("收集已结束，没有新复制的内容。")
        case .next:
            guard pasteQueue.phase == .ready, panel.allowsQueueShortcut else { return }
            let index = pasteQueue.position + 1, total = pasteQueue.count
            do {
                let copied = try pasteQueue.take { [unowned self] id in _ = try copyHistory(id: id) }
                guard copied else { return }
                autoPaste.cancel()
                if panel.isVisible && NSApp.isActive { panel.dismiss(); restoreFocus() }
                let hint = index == total ? "已复制最后一条（\(index)/\(total)），按 ⌘V 粘贴。" :
                                             "已复制第 \(index)/\(total) 条，按 ⌘V 粘贴。"
                panel.showPasteHint(hint)
            } catch {
                let hint = error.localizedDescription + " 可在「连续粘贴」中重试或跳过。"
                if !panel.isVisible || !NSApp.isActive { openHistory() }
                panel.showPasteHint(hint)
            }
        case .skip:
            pasteQueue.skipFailed()
        case .cancel:
            pasteQueue.cancel()
            panel.showPasteHint("已取消连续粘贴。")
        }
        syncQueue()
    }

    @objc private func queueMenuAction(_ item: NSMenuItem) {
        if let action = QueueAction(rawValue: item.tag) { performQueue(action) }
    }

    private func prune(days: Int) throws {
        try store.prune(before: Date().addingTimeInterval(-Double(days) * 86400))
    }

    @objc private func cleanup() {
        do { try prune(days: retentionDays); panel.refresh() }
        catch { reportStorageError(error) }
    }

    private func reportStorageError(_ error: Error) {
        storageError = error.localizedDescription
        refreshStatus()
    }

    private func showError(_ title: String, _ detail: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.addButton(withTitle: "好")
        alert.runModal()
    }

    private func makeMenuBar() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.target = self
        item.button?.action = #selector(statusClicked)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        statusItem = item

        let menu = NSMenu()
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "退出拾贴", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        menu.addItem(appMenuItem)
        let editItem = NSMenuItem()
        let edit = NSMenu(title: "编辑")
        for (title, action, key) in [("剪切", "cut:", "x"), ("复制", "copy:", "c"),
                                     ("粘贴", "paste:", "v"), ("全选", "selectAll:", "a")] {
            edit.addItem(withTitle: title, action: Selector(action), keyEquivalent: key)
        }
        editItem.submenu = edit
        menu.addItem(editItem)
        NSApp.mainMenu = menu
    }

    private func refreshStatus() {
        let name = storageError != nil ? "exclamationmark.triangle" :
                   (pasteQueue.phase != .idle ? "square.stack.3d.up" : (paused ? "pause.circle" : "list.clipboard"))
        let button = statusItem?.button
        button?.image = NSImage(systemSymbolName: name, accessibilityDescription: "拾贴")
        if button?.image == nil { button?.title = "拾贴" }
        if pasteQueue.phase == .idle {
            button?.toolTip = paused ? "拾贴（已暂停）" : "拾贴 · 打开历史 \(shortcutLabel)，右键显示菜单"
        } else {
            button?.toolTip = "拾贴 · " + pasteQueue.progress + (nextBinding.map { " · 复制下一条 " + $0.label } ?? "")
        }
    }

    @objc private func statusClicked() {
        guard let event = NSApp.currentEvent, let button = statusItem?.button else { return }
        if event.type != .rightMouseUp && !event.modifierFlags.contains(.control) {
            togglePanel()
            return
        }
        let menu = NSMenu()
        for (title, selector) in [("打开历史   \(shortcutLabel)", #selector(openHistory)),
                                  (paused ? "继续记录" : "暂停记录", #selector(togglePause)),
                                  ("反馈与建议…", #selector(openFeedback)),
                                  ("退出拾贴", #selector(quitApp))] {
            let item = menu.addItem(withTitle: title, action: selector, keyEquivalent: "")
            item.target = self
        }
        let queueItem = NSMenuItem(title: pasteQueue.progress, action: nil, keyEquivalent: "")
        let sub = NSMenu()
        sub.autoenablesItems = false
        for (title, action, enabled) in pasteQueue.actions(paused: paused) {
            let label = action == .next ? title + (nextBinding.map { "   " + $0.label } ?? "") : title
            let option = NSMenuItem(title: label, action: #selector(queueMenuAction(_:)), keyEquivalent: "")
            option.tag = action.rawValue
            option.target = self
            option.isEnabled = enabled
            sub.addItem(option)
        }
        queueItem.submenu = sub
        menu.insertItem(queueItem, at: 1)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: -2), in: button)
    }

    @objc private func togglePause() {
        if !paused && pasteQueue.phase == .collecting { capture.captureChange() }
        paused.toggle()
        prefs.set(paused, forKey: "Paused")
        if paused {
            capture.stop()
            if pasteQueue.phase == .collecting { pasteQueue.finish() }
        } else { capture.start() }
        syncQueue()
    }

    private func togglePanel() {
        if panel.isVisible && NSApp.isActive { autoPaste.cancel(); panel.dismiss(); restoreFocus() }
        else { openHistory() }
    }

    @objc private func openHistory() {
        autoPaste.cancel()
        let active = NSWorkspace.shared.frontmostApplication
        previousApp = active?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : active
        if autoPasteEnabled { autoPaste.captureTarget() }
        cleanup()
        panel.show()
        if let message = storageError {
            storageError = nil
            refreshStatus()
            showError("历史记录存储出错", message)
        }
    }

    private func copyHistory(id: Int64) throws -> Int {
        let revision = try store.copy(id: id, writing: capture.copy, onHistoryError: reportStorageError)
        panel.refresh(afterCopy: id)
        return revision
    }

    private func select(_ clip: Clip) {
        let revision: Int
        do { revision = try copyHistory(id: clip.id) }
        catch {
            showError("无法复制这条记录", error.localizedDescription)
            return
        }
        panel.dismiss()
        if clip.kind == .image || clip.kind == .files {
            autoPaste.cancel()
            panel.showPasteHint("所选内容已复制，回到目标应用后按 ⌘V 粘贴。")
            restoreFocus()
            return
        }
        guard autoPasteEnabled else { restoreFocus(); return }
        previousApp = nil
        autoPaste.pasteIfPossible(revision: revision) { [weak self] sent in
            guard let self, !sent else { return }
            panel.showPasteHint("所选内容已复制，可回到目标应用按 ⌘V 粘贴。")
        }
    }

    private func restoreFocus() {
        if let previousApp, !previousApp.isTerminated,
           NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier {
            previousApp.activate(options: [])
        }
        previousApp = nil
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if panel != nil { openHistory() }
        return true
    }

    @objc private func openFeedback() {
        if let url = URL(string: "https://github.com/tangliin/ClipboardShelf/issues") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func quitApp() { NSApp.terminate(nil) }

    func applicationWillTerminate(_ notification: Notification) {
        autoPaste.cancel()
        capture?.stop()
        cleanupTimer?.invalidate()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }
}

let application = NSApplication.shared
private let delegate = ShelfApp()
application.setActivationPolicy(.accessory)
application.delegate = delegate
application.run()
