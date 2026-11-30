import AppKit
import Carbon.HIToolbox

@main
struct PreviewCheck {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let parent = NSWindow(contentRect: NSRect(x: 60, y: 60, width: 620, height: 440),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let search = NSSearchField(frame: NSRect(x: 10, y: 10, width: 340, height: 28))
        parent.contentView!.addSubview(search)
        parent.makeKeyAndOrderFront(nil)
        app.activate(ignoringOtherApps: true)
        spin()
        parent.makeFirstResponder(search)
        let preview = ClipPreview()
        let lines = String(repeating: "换行测试🙂\n", count: 130)
        // Search order differs from document order; the sheet must scroll to the earliest hit.
        // The alias-only word is absent from the body and should add no highlight.
        let query = " ÉTÉ　例😀.org\t别名词"
        let text = lines + "例😀.ORG\n" + lines + "例😀.orG\n例😀Xorg\n结尾 été"
        let original = text as NSString
        for closeKey in [kVK_Space, kVK_Escape] {
            preview.show(text: text, query: query, from: parent)
            spin()
            let sheet = parent.attachedSheet!
            let scroll = sheet.contentView!.subviews.compactMap { $0 as? NSScrollView }.first!
            let view = scroll.documentView as! NSTextView
            precondition(view.string == text && view.isSelectable && !view.isEditable)
            let attrs = view.textStorage!
            let match = original.range(of: "例😀.ORG")
            for needle in ["例😀.ORG", "例😀.orG", "été"] {
                let range = original.range(of: needle)
                precondition(attrs.attribute(.backgroundColor, at: range.location, effectiveRange: nil) != nil)
            }
            let nonmatch = original.range(of: "例😀Xorg")
            precondition(attrs.attribute(.backgroundColor, at: nonmatch.location, effectiveRange: nil) == nil)

            let layout = view.layoutManager!
            let container = view.textContainer!
            layout.ensureLayout(for: container)
            let glyphs = layout.glyphRange(forCharacterRange: match, actualCharacterRange: nil)
            let rect = layout.boundingRect(forGlyphRange: glyphs, in: container)
                             .offsetBy(dx: view.textContainerOrigin.x, dy: view.textContainerOrigin.y)
            precondition(view.visibleRect.intersects(rect), "First matching line must be visible")

            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                         timestamp: 0, windowNumber: sheet.windowNumber, context: nil,
                                         characters: closeKey == kVK_Space ? " " : "\u{1B}",
                                         charactersIgnoringModifiers: "", isARepeat: false, keyCode: UInt16(closeKey))!
            sheet.sendEvent(event)
            spin()
            precondition(parent.attachedSheet == nil)
            precondition((parent.firstResponder as? NSTextView)?.delegate === search)
        }
        parent.orderOut(nil)
        print("Passed multiline full text, literal Unicode highlights, visible match, Space/Esc and focus restoration.")
    }

    private static func spin() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
    }
}
