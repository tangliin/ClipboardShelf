import AppKit
import ApplicationServices
import Carbon.HIToolbox

// Closures retain the specific running application and AX object, not any field contents.
struct PasteOrigin {
    let pid: pid_t
    let activate: () -> Bool
    let focusStillMatches: (() -> Bool)?
}

protocol PasteSystem {
    var ownPID: pid_t { get }
    var foreground: pid_t? { get }
    var revision: Int { get }
    var time: TimeInterval { get }
    var maySend: Bool { get }
    func capture() -> PasteOrigin?
    func preparePaste(to pid: pid_t) -> (() -> Void)?
    func schedule(_ action: @escaping () -> Void)
}

final class AutoPaste {
    private let system: PasteSystem
    private var observer: NSObjectProtocol?
    private var origin: PasteOrigin?
    private var generation = UUID()
    private var pending: ((Bool) -> Void)?

    convenience init() {
        self.init(system: MacPasteSystem())
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
                self?.foregroundChanged(to: app.processIdentifier)
            }
        }
    }

    init(system: PasteSystem) { self.system = system }

    deinit {
        if let observer { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
    }

    func captureTarget() {
        cancel()
        origin = system.capture()
    }

    func cancel() {
        generation = UUID()
        origin = nil
        pending = nil
    }

    func foregroundChanged(to pid: pid_t) {
        guard let origin, pid != system.ownPID, pid != origin.pid else { return }
        finish(false)
    }

    func pasteIfPossible(revision: Int, completion: @escaping (Bool) -> Void) {
        guard pending == nil, let origin else { completion(false); return }
        pending = completion
        let token = generation
        let deadline = system.time + 0.55
        let front = system.foreground
        if front == system.ownPID {
            // Also restore a noneditable client for manual paste. Never activate over a third app.
            let accepted = origin.activate()
            guard token == generation else { return }
            guard accepted else { finish(false); return }
        } else if front != origin.pid {
            finish(false)
            return
        }
        guard token == generation else { return }
        guard origin.focusStillMatches != nil, system.maySend else { finish(false); return }
        attempt(token: token, revision: revision, deadline: deadline)
    }

    private func attempt(token: UUID, revision: Int, deadline: TimeInterval) {
        guard token == generation, pending != nil, let origin else { return }
        guard system.time < deadline, system.revision == revision, system.maySend else { finish(false); return }
        let front = system.foreground
        if front == system.ownPID {
            system.schedule { [weak self] in self?.attempt(token: token, revision: revision, deadline: deadline) }
            return
        }
        guard front == origin.pid, let post = system.preparePaste(to: origin.pid) else { finish(false); return }
        let matches = origin.focusStillMatches?() == true
        // AX may have blocked briefly. Validate the cheap conditions again immediately before posting.
        guard token == generation else { return }
        guard matches, system.foreground == origin.pid, system.revision == revision, system.time < deadline,
              system.maySend else { finish(false); return }
        post()
        finish(true)
    }

    private func finish(_ sent: Bool) {
        let callback = pending
        cancel()
        callback?(sent)
    }
}

private struct MacPasteSystem: PasteSystem {
    var ownPID: pid_t { ProcessInfo.processInfo.processIdentifier }
    var foreground: pid_t? { NSWorkspace.shared.frontmostApplication?.processIdentifier }
    var revision: Int { NSPasteboard.general.changeCount }
    var time: TimeInterval { ProcessInfo.processInfo.systemUptime }
    var maySend: Bool { AXIsProcessTrusted() && CGPreflightPostEventAccess() && !IsSecureEventInputEnabled() }

    func capture() -> PasteOrigin? {
        guard let app = NSWorkspace.shared.frontmostApplication, !app.isTerminated else { return nil }
        let pid = app.processIdentifier
        guard pid > 0, pid != ownPID else { return nil }
        var matches: (() -> Bool)?
        if maySend {
            let client = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(client, 0.08)
            if let element = focusedField(client, pid: pid), foreground == pid {
                matches = {
                    guard !app.isTerminated, let current = focusedField(client, pid: pid) else { return false }
                    return CFEqual(element, current)
                }
            }
        }
        guard foreground == pid, !app.isTerminated else { return nil }
        return PasteOrigin(pid: pid, activate: { !app.isTerminated && app.activate(options: []) },
                           focusStillMatches: matches)
    }

    private func focusedField(_ client: AXUIElement, pid: pid_t) -> AXUIElement? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(client, kAXFocusedUIElementAttribute as CFString, &raw) == .success,
              let raw, CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
        let element = raw as! AXUIElement
        var owner: pid_t = 0
        guard AXUIElementGetPid(element, &owner) == .success, owner == pid else { return nil }
        AXUIElementSetMessagingTimeout(element, 0.08)
        var role: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role) == .success,
              let roleName = role as? String,
              [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole].contains(roleName) else { return nil }
        var subrole: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subrole)
        switch status {
        case .success:
            guard let name = subrole as? String, name != kAXSecureTextFieldSubrole else { return nil }
        case .noValue, .attributeUnsupported: break
        default: return nil
        }
        var protected: CFTypeRef?
        let protection = NSAccessibility.Attribute.containsProtectedContent.rawValue as CFString
        let protectionStatus = AXUIElementCopyAttributeValue(element, protection, &protected)
        if protectionStatus == .success {
            guard (protected as? Bool) == false else { return nil }
        } else if protectionStatus != .attributeUnsupported && protectionStatus != .noValue {
            return nil
        }
        var enabled: CFTypeRef?
        let enabledStatus = AXUIElementCopyAttributeValue(element, kAXEnabledAttribute as CFString, &enabled)
        if enabledStatus == .success {
            guard (enabled as? Bool) == true else { return nil }
        } else if enabledStatus != .attributeUnsupported && enabledStatus != .noValue {
            return nil
        }
        // Ask only whether text can be set. Never fetch AXValue, AXSelectedText or any text range.
        for attribute in [kAXValueAttribute, kAXSelectedTextAttribute] {
            var settable = DarwinBoolean(false)
            if AXUIElementIsAttributeSettable(element, attribute as CFString, &settable) == .success,
               settable.boolValue { return element }
        }
        return nil
    }

    func schedule(_ action: @escaping () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(35), execute: action)
    }

    func preparePaste(to pid: pid_t) -> (() -> Void)? {
        guard let code = Self.pasteKey(),
              let source = CGEventSource(stateID: .privateState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false) else { return nil }
        down.flags = .maskCommand
        up.flags = .maskCommand
        return {
            down.postToPid(pid)
            up.postToPid(pid)
        }
    }

    // The physical key for “V” differs on layouts such as Dvorak. Honor the Command layer.
    private static func pasteKey() -> CGKeyCode? {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let property = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue()
        guard let bytes = CFDataGetBytePtr(data) else { return nil }
        let layout = UnsafeRawPointer(bytes).assumingMemoryBound(to: UCKeyboardLayout.self)
        let keyboardType = UInt32(LMGetKbdType())
        for code: UInt16 in 0..<128 {
            var state: UInt32 = 0
            var length = 0
            var character = UniChar(0)
            let status = UCKeyTranslate(layout, code, UInt16(kUCKeyActionDown), UInt32(cmdKey >> 8),
                                        keyboardType, OptionBits(kUCKeyTranslateNoDeadKeysMask), &state,
                                        1, &length, &character)
            if status == noErr, length == 1, character == 0x76 || character == 0x56 { return code }
        }
        return nil
    }
}
