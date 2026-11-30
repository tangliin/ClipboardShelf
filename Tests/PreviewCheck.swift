import AppKit
import Carbon.HIToolbox

@main
struct PreviewCheck {
    static func main() {
        checkResultRows()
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
        print("Passed contextual result snippets, multiline full text, Unicode highlights, visible match, Space/Esc and focus restoration.")
    }

    private static func checkResultRows() {
        let long = String(repeating: "开头相同的记录。\n", count: 1600) +
                   "🙂abcdefghijk计划\r\n交付给Été。参考链接为 https://example.org/资料。"
        let result = SearchTerms("项目　计划 été 交付").row(text: long, alias: "项目🔖")
        func marked(_ text: String, _ hits: [NSRange]) -> [String] {
            hits.map { (text as NSString).substring(with: $0) }
        }
        precondition(result.title == "项目🔖" && marked(result.title, result.titleMatches) == ["项目"])
        precondition(result.snippet.hasPrefix("…🙂") && !result.snippet.contains("\n"))
        precondition(marked(result.snippet, result.snippetMatches) == ["计划", "交付", "Été"])
        let natural = SearchTerms("").row(text: "\r\n　目录\n \n 第二行", alias: "")
        precondition(natural.title == "目录" && natural.snippet == "第二行")
        let single = SearchTerms("ab ABC").row(text: "🙂aBc!", alias: "")
        precondition(single.snippet.isEmpty && marked(single.title, single.titleMatches) == ["aBc"])
        precondition(SearchTerms("").row(text: "\r\n\t", alias: "").title == "空白文本")
        let alias = SearchTerms("入口").row(text: "https://example.org", alias: String(repeating: "名", count: 150) + "入口")
        precondition(alias.title.hasPrefix("…") && marked(alias.title, alias.titleMatches) == ["入口"])
        precondition(alias.snippet == "https://example.org" && alias.snippetMatches.isEmpty)
        let repeatedWord = String(repeating: "研", count: 150)
        let clipped = SearchTerms(repeatedWord).row(text: String(repeating: "前", count: 300) + repeatedWord, alias: "")
        precondition(clipped.snippet.hasPrefix("…") && clipped.snippet.hasSuffix("…"))
        precondition(marked(clipped.snippet, clipped.snippetMatches).first?.hasPrefix("研研") == true)
        let noQuery = SearchTerms("").row(text: String(repeating: "a", count: 51) + "👩‍💻接续", alias: "")
        precondition(noQuery.title.contains("👩‍💻") && noQuery.snippet == "接续")
        for prefix in [String(repeating: "例", count: 40), String(repeating: "x", count: 40)] {
            let line = prefix + "目标WORD"
            let terms = SearchTerms("word")
            let ordinary = terms.row(text: line, alias: "")
            precondition(ordinary.title == line && ordinary.snippetMatches.first!.location <= 13)
            precondition(marked(ordinary.snippet, ordinary.snippetMatches) == ["WORD"])
            let named = terms.row(text: "https://example.org", alias: line)
            precondition(named.titleMatches.first!.location <= 13 && marked(named.title, named.titleMatches) == ["WORD"])
        }
    }

    private static func spin() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
    }
}
