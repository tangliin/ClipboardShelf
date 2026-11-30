import Foundation

// All focus IDs, permissions, events and pasteboard revisions in this executable are simulated.
private final class FakePasteSystem: PasteSystem {
    let ownPID: pid_t = 1
    var foreground: pid_t? = 2
    var revision = 8
    var time: TimeInterval = 10
    var trusted = true
    var secure = false
    var maySend: Bool { trusted && !secure }
    var editable = true
    var focusedElement = 11
    var allowsActivation = true
    var acceptsEvents = true
    var activateCount = 0
    var postCount = 0
    var afterFocusCheck: (() -> Void)?
    var callbacks: [() -> Void] = []

    func capture() -> PasteOrigin? {
        guard let pid = foreground, pid != ownPID else { return nil }
        let captured = focusedElement
        let matches: () -> Bool = {
            let same = self.editable && !self.secure && self.focusedElement == captured
            self.afterFocusCheck?()
            return same
        }
        return PasteOrigin(pid: pid, activate: {
            self.activateCount += 1
            return self.allowsActivation
        }, focusStillMatches: editable && maySend ? matches : nil)
    }
    func preparePaste(to pid: pid_t) -> (() -> Void)? {
        guard acceptsEvents else { return nil }
        return {
            precondition(self.foreground == pid)
            self.postCount += 1
        }
    }
    func schedule(_ action: @escaping () -> Void) { callbacks.append(action) }

    func tick() {
        time += 0.035
        let ready = callbacks
        callbacks.removeAll()
        ready.forEach { $0() }
    }
}

@main
struct AutoPasteCheck {
    private static func fixture() -> (FakePasteSystem, AutoPaste) {
        let fake = FakePasteSystem()
        let controller = AutoPaste(system: fake)
        controller.captureTarget()
        fake.foreground = fake.ownPID
        return (fake, controller)
    }

    static func main() {
        do {
            let (f, p) = fixture()
            var replies = [Bool]()
            p.pasteIfPossible(revision: 8) { replies.append($0) }
            precondition(f.activateCount == 1 && f.postCount == 0 && replies.isEmpty)
            let staleTimer = f.callbacks[0]
            f.tick()
            f.foreground = 2
            f.tick()
            staleTimer()
            precondition(replies == [true] && f.postCount == 1)
        }

        for failure in ["permission", "secureInput", "changedField", "readOnly", "revisedClipboard",
                        "unrelatedApp", "timeout", "unavailableKeyboard", "activationFailed"] {
            let (f, p) = fixture()
            var replies = [Bool]()
            if failure == "activationFailed" { f.allowsActivation = false }
            p.pasteIfPossible(revision: 8) { replies.append($0) }
            f.foreground = 2
            switch failure {
            case "permission": f.trusted = false
            case "secureInput": f.secure = true
            case "changedField": f.focusedElement = 12
            case "readOnly": f.editable = false
            case "revisedClipboard": f.revision = 9
            case "unrelatedApp": f.foreground = 3
            case "timeout": f.foreground = f.ownPID; f.time += 1
            case "unavailableKeyboard": f.acceptsEvents = false
            default: break
            }
            f.tick()
            precondition(replies == [false] && f.postCount == 0, failure)
        }

        for lateChange in ["clipboard", "app", "timeout", "secureInput", "cancel"] {
            let (f, p) = fixture()
            var replies = [Bool]()
            p.pasteIfPossible(revision: 8) { replies.append($0) }
            f.foreground = 2
            f.afterFocusCheck = {
                switch lateChange {
                case "clipboard": f.revision += 1
                case "app": f.foreground = 3
                case "timeout": f.time += 1
                case "secureInput": f.secure = true
                default: p.cancel()
                }
            }
            f.tick()
            precondition(replies == (lateChange == "cancel" ? [] : [false]) && f.postCount == 0, lateChange)
        }

        for interruption in ["cancel", "reopen", "switchAwayAndBack"] {
            let (f, p) = fixture()
            var replies = [Bool]()
            p.pasteIfPossible(revision: 8) { replies.append($0) }
            if interruption == "cancel" { p.cancel() }
            if interruption == "reopen" { f.foreground = 2; p.captureTarget() }
            if interruption == "switchAwayAndBack" { p.foregroundChanged(to: 3) }
            f.foreground = 2
            f.tick()
            precondition(replies == (interruption == "switchAwayAndBack" ? [false] : []) && f.postCount == 0)
            if interruption == "reopen" {
                p.pasteIfPossible(revision: 8) { replies.append($0) }
                precondition(replies == [true] && f.postCount == 1)
            }
        }

        for reason in ["notEditableAtCapture", "noPermissionAtCapture", "differentApp", "ourAppAtCapture"] {
            let f = FakePasteSystem()
            if reason == "ourAppAtCapture" { f.foreground = f.ownPID }
            if reason == "notEditableAtCapture" { f.editable = false }
            if reason == "noPermissionAtCapture" { f.trusted = false }
            let p = AutoPaste(system: f)
            p.captureTarget()
            f.foreground = reason == "differentApp" ? 3 : f.ownPID
            f.editable = true
            f.trusted = true
            var replies = [Bool]()
            p.pasteIfPossible(revision: 8) { replies.append($0) }
            let restoresForManualPaste = reason == "notEditableAtCapture" || reason == "noPermissionAtCapture"
            precondition(replies == [false] && f.postCount == 0 && f.activateCount == (restoresForManualPaste ? 1 : 0))
        }
        print("Auto-paste passed simulated focus, permission, secure input, revision, deadline, cancellation and one-shot checks.")
    }
}
