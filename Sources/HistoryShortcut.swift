import AppKit
import Carbon.HIToolbox

enum ShortcutError: LocalizedError {
    case modifierRequired, unsupportedKey

    var errorDescription: String? {
        switch self {
        case .modifierRequired: return "快捷键至少需要包含 ⌘、⌃ 或 ⌥ 中的一个修饰键。"
        case .unsupportedKey: return "请选择字母、数字、标点、功能键或导航键。"
        }
    }
}

struct ShortcutChord: Equatable {
    fileprivate let keyCode: UInt32
    fileprivate let modifiers: UInt32
    private let keyName: String

    static let standard = ShortcutChord(keyCode: UInt32(kVK_ANSI_Grave),
                                        modifiers: UInt32(cmdKey), keyName: "`")
    private static let preferenceKey = "historyShortcut"
    private static let knownModifiers = UInt32(controlKey | optionKey | shiftKey | cmdKey)
    private static let requiredModifiers = UInt32(controlKey | optionKey | cmdKey)
    private static let namedKeys: [Int: String] = [
        kVK_Return: "↩", kVK_Tab: "⇥", kVK_Space: "空格", kVK_Delete: "⌫",
        kVK_Escape: "Esc", kVK_ForwardDelete: "⌦", kVK_Home: "Home", kVK_End: "End",
        kVK_PageUp: "Page Up", kVK_PageDown: "Page Down", kVK_LeftArrow: "←",
        kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓", kVK_ANSI_KeypadEnter: "⌤",
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5",
        kVK_F6: "F6", kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10",
        kVK_F11: "F11", kVK_F12: "F12", kVK_F13: "F13", kVK_F14: "F14", kVK_F15: "F15",
        kVK_F16: "F16", kVK_F17: "F17", kVK_F18: "F18", kVK_F19: "F19", kVK_F20: "F20"
    ]

    var label: String {
        [(controlKey, "⌃"), (optionKey, "⌥"), (shiftKey, "⇧"), (cmdKey, "⌘")]
            .filter { modifiers & UInt32($0.0) != 0 }.map { $0.1 }.joined() + keyName
    }

    var queueChord: ShortcutChord? {
        guard modifiers & UInt32(shiftKey) == 0 else { return nil }
        return ShortcutChord(keyCode: keyCode, modifiers: modifiers | UInt32(shiftKey), keyName: keyName)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.keyCode == rhs.keyCode && lhs.modifiers == rhs.modifiers
    }

    private init(keyCode: UInt32, modifiers: UInt32, keyName: String) {
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.keyName = keyName
    }

    init(event: NSEvent) throws {
        guard event.type == .keyDown else { throw ShortcutError.unsupportedKey }
        let flags = event.modifierFlags
        var mods: UInt32 = 0
        if flags.contains(.control) { mods |= UInt32(controlKey) }
        if flags.contains(.option) { mods |= UInt32(optionKey) }
        if flags.contains(.shift) { mods |= UInt32(shiftKey) }
        if flags.contains(.command) { mods |= UInt32(cmdKey) }
        guard mods & Self.requiredModifiers != 0 else { throw ShortcutError.modifierRequired }

        let code = Int(event.keyCode)
        let name: String
        if let special = Self.namedKeys[code] {
            name = special
        } else {
            // Translate with the active keyboard layout before adding the modifier symbols.
            let candidates = [event.characters(byApplyingModifiers: []), event.charactersIgnoringModifiers]
            if let character = candidates.compactMap({ $0 }).first(where: Self.isPrintableKey) {
                name = character.uppercased()
            } else if code == kVK_ANSI_Grave {
                name = "`"
            } else {
                throw ShortcutError.unsupportedKey
            }
        }
        self.init(keyCode: UInt32(code), modifiers: mods, keyName: name)
    }

    private static func isPrintableKey(_ value: String) -> Bool {
        value.count == 1 && value.unicodeScalars.allSatisfy {
            !CharacterSet.controlCharacters.contains($0) && !CharacterSet.whitespacesAndNewlines.contains($0)
                && $0.properties.generalCategory != .privateUse
        }
    }

    static func load(from defaults: UserDefaults) -> ShortcutChord {
        guard let saved = defaults.dictionary(forKey: preferenceKey),
              let keyCode = saved["keyCode"] as? UInt32, keyCode <= 127,
              let modifiers = saved["modifiers"] as? UInt32,
              modifiers & ~knownModifiers == 0, modifiers & requiredModifiers != 0,
              let name = saved["keyName"] as? String, !name.isEmpty, name.count <= 16 else {
            return .standard
        }
        return Self(keyCode: keyCode, modifiers: modifiers, keyName: name)
    }

    func save(to defaults: UserDefaults) {
        defaults.set(["keyCode": keyCode, "modifiers": modifiers, "keyName": keyName],
                     forKey: Self.preferenceKey)
    }
}

final class HistoryShortcut {
    // Carbon hot key APIs and ID assignment are confined to the main thread.
    private static let signature: OSType = 0x53685465
    private static var nextID: UInt32 = 0
    private static var actions: [UInt32: () -> Void] = [:]
    private static var handler: EventHandlerRef?
    private static var held: Set<UInt32> = []

    private let registration: (id: UInt32, hotKey: EventHotKeyRef)

    init?(chord: ShortcutChord = .standard, action: @escaping () -> Void) {
        let registered = Self.onMain { Self.register(chord, action: action) }
        guard let registered else { return nil }
        registration = registered
    }

    deinit {
        let (id, hotKey) = registration
        Self.onMain {
            UnregisterEventHotKey(hotKey)
            Self.actions.removeValue(forKey: id)
            Self.held.remove(id)
            Self.removeUnusedHandler()
        }
    }

    private static func register(_ chord: ShortcutChord, action: @escaping () -> Void)
        -> (UInt32, EventHotKeyRef)? {
        if handler == nil {
            var events = [kEventHotKeyPressed, kEventHotKeyReleased].map {
                EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32($0))
            }
            let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
                var pressed = EventHotKeyID()
                let result = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                               EventParamType(typeEventHotKeyID), nil,
                                               MemoryLayout<EventHotKeyID>.size, nil, &pressed)
                guard result == noErr, pressed.signature == HistoryShortcut.signature,
                      let action = HistoryShortcut.actions[pressed.id] else {
                    return OSStatus(eventNotHandledErr)
                }
                if GetEventKind(event) == UInt32(kEventHotKeyReleased) {
                    HistoryShortcut.held.remove(pressed.id)
                } else if HistoryShortcut.held.insert(pressed.id).inserted { action() }
                return noErr
            }, 2, &events, nil, &handler)
            guard status == noErr else { return nil }
        }
        repeat { nextID &+= 1 } while actions[nextID] != nil
        let identifier = EventHotKeyID(signature: signature, id: nextID)
        var hotKey: EventHotKeyRef?
        let status = RegisterEventHotKey(chord.keyCode, chord.modifiers, identifier,
                                         GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &hotKey)
        guard status == noErr, let hotKey else {
            removeUnusedHandler()
            return nil
        }
        actions[identifier.id] = action
        return (identifier.id, hotKey)
    }

    private static func removeUnusedHandler() {
        if actions.isEmpty, let handler {
            RemoveEventHandler(handler)
            self.handler = nil
        }
    }

    private static func onMain<T>(_ block: () -> T) -> T {
        Thread.isMainThread ? block() : DispatchQueue.main.sync(execute: block)
    }
}
