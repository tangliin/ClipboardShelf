import AppKit
import Carbon.HIToolbox

/// Run in a logged-in macOS session. The helper process holds a real global registration,
/// but the test never synthesizes system input or touches the app's preferences.
@main
struct ShortcutCheck {
    static let flags: NSEvent.ModifierFlags = [.command, .control, .option, .shift]

    static func key(_ keyCode: Int, flags: NSEvent.ModifierFlags, characters: String = "") -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                         timestamp: 0, windowNumber: 0, context: nil,
                         characters: characters, charactersIgnoringModifiers: characters,
                         isARepeat: false, keyCode: UInt16(keyCode))!
    }

    static func holdForParent(_ chord: ShortcutChord) {
        guard let shortcut = HistoryShortcut(chord: chord, action: {}) else { exit(2) }
        withExtendedLifetime(shortcut) {
            FileHandle.standardOutput.write(Data([1]))
            _ = FileHandle.standardInput.readData(ofLength: 1)
        }
    }

    static func main() throws {
        _ = NSApplication.shared
        let first = try ShortcutChord(event: key(kVK_F18, flags: flags))
        let other = try ShortcutChord(event: key(kVK_F19, flags: flags))
        if CommandLine.arguments.dropFirst().first == "--reserve-for-test" {
            holdForParent(other)
            return
        }

        let suite = "local.clipboardshelf.test.\(UUID().uuidString)"
        let prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }
        let grave = try ShortcutChord(event: key(kVK_ANSI_Grave, flags: .command, characters: "`"))
        let shifted = try ShortcutChord(event: key(kVK_ANSI_Grave, flags: [.command, .shift], characters: "~"))
        precondition(ShortcutChord.load(from: prefs) == grave && .standard != shifted)
        precondition(ShortcutChord.standard.label == "⌘`")
        precondition(ShortcutChord.standard.queueChord == shifted && shifted.queueChord == nil)

        // Existing installations may have explicitly saved the earlier default or another chord.
        prefs.set(["keyCode": kVK_ANSI_V, "modifiers": controlKey | shiftKey, "keyName": "V"],
                  forKey: "historyShortcut")
        let previous = try ShortcutChord(event: key(kVK_ANSI_V, flags: [.control, .shift], characters: "v"))
        precondition(ShortcutChord.load(from: prefs) == previous)
        prefs.set(["keyCode": kVK_ANSI_Grave, "modifiers": cmdKey, "keyName": "`"], forKey: "historyShortcut")
        precondition(ShortcutChord.load(from: prefs) == grave)
        for invalid: NSEvent.ModifierFlags in [[], .shift, .capsLock] {
            precondition((try? ShortcutChord(event: key(kVK_F18, flags: invalid))) == nil)
        }
        precondition(first.label == "⌃⌥⇧⌘F18")

        let helper = Process()
        helper.executableURL = Bundle.main.executableURL!
        helper.arguments = ["--reserve-for-test"]
        let ready = Pipe(), control = Pipe()
        helper.standardOutput = ready
        helper.standardInput = control
        try helper.run()
        defer {
            if helper.isRunning { helper.terminate() }
            helper.waitUntilExit()
        }
        precondition(ready.fileHandleForReading.readData(ofLength: 1) == Data([1]),
                     "The test helper could not reserve the test-only shortcut.")
        var active: HistoryShortcut? = try requireRegistration(first)
        first.save(to: prefs)
        withExtendedLifetime(active) {
            precondition(HistoryShortcut(chord: other, action: {}) == nil,
                         "An exclusive shortcut held by another process was accepted.")
            precondition(HistoryShortcut(chord: first, action: {}) == nil,
                         "A failed competing registration released the original shortcut.")
        }
        precondition(ShortcutChord.load(from: UserDefaults(suiteName: suite)!) == first)

        control.fileHandleForWriting.closeFile()
        helper.waitUntilExit()
        precondition(helper.terminationStatus == 0)
        active = try requireRegistration(other)
        _ = try requireRegistration(first) // The old binding is available again.
        other.save(to: prefs)
        precondition(ShortcutChord.load(from: UserDefaults(suiteName: suite)!) == other)
        withExtendedLifetime(active) {
            precondition(HistoryShortcut(chord: other, action: {}) == nil)
        }
        active = nil
        _ = try requireRegistration(other)
        print("Passed Command–grave default, existing preferences, invalid modifiers, cross-process conflict and rebinding.")
    }

    static func requireRegistration(_ chord: ShortcutChord) throws -> HistoryShortcut {
        guard let result = HistoryShortcut(chord: chord, action: {}) else {
            throw NSError(domain: "ShortcutCheck", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Could not reserve the test shortcut " + chord.label
            ])
        }
        return result
    }
}
