import Foundation

struct ResultRow {
    let title: String
    let snippet: String
    let titleMatches: [NSRange]
    let snippetMatches: [NSRange]
}

/// Both filtering and preview highlighting use literal, case-insensitive substring matches.
final class SearchTerms {
    static let options: NSString.CompareOptions = [.caseInsensitive, .literal]
    let words: [String]

    init(_ query: String) {
        words = query.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    func matches(text: NSString, alias: NSString) -> Bool {
        words.allSatisfy {
            text.range(of: $0, options: Self.options).location != NSNotFound ||
                alias.range(of: $0, options: Self.options).location != NSNotFound
        }
    }

    func row(text: String, alias: String) -> ResultRow {
        let body = text as NSString
        let name = alias as NSString
        let named = name.rangeOfCharacter(from: Self.content).location != NSNotFound
        let heading = named ? name : body
        let titleStart = heading.rangeOfCharacter(from: Self.content).location
        guard titleStart != NSNotFound else {
            return ResultRow(title: "空白文本", snippet: "", titleMatches: [], snippetMatches: [])
        }
        // A long alias can match beyond the normal title cutoff. Keep that hit visible.
        let nameHit = named ? firstHit(in: heading, words: words, from: titleStart) : nil
        let distantNameHit = nameHit.flatMap {
            $0.location - titleStart > Self.prominentStart || NSMaxRange($0) - titleStart > 52 ? $0 : nil
        }
        let titleRange = window(in: heading, from: titleStart, around: distantNameHit, limit: 52, firstLine: !named)
        let titleEnd = NSMaxRange(titleRange)
        let moreTitle = titleEnd < heading.length && !Self.isSpace(heading.character(at: titleEnd))
        let title = fragment(heading, range: titleRange, leading: named && titleRange.location > titleStart,
                             trailing: moreTitle)

        // Give the second line to terms not already visible in the first. Without a body
        // hit it shows the next meaningful text instead of repeating a short title.
        let rest = named ? 0 : NSMaxRange(titleRange)
        let remaining = NSRange(location: rest, length: body.length - rest)
        let next = body.rangeOfCharacter(from: Self.content, options: [], range: remaining).location
        let shown = heading.substring(with: titleRange) as NSString
        let missing = words.filter { shown.range(of: $0, options: Self.options).location > Self.prominentStart }
        var hit = firstHit(in: body, words: missing, from: 0)
        if hit == nil, next != NSNotFound, missing.count != words.count {
            hit = firstHit(in: body, words: words, from: next)
        }
        guard hit != nil || next != NSNotFound else {
            return ResultRow(title: title.text, snippet: "", titleMatches: title.hits, snippetMatches: [])
        }
        let begin = hit == nil ? next : body.rangeOfCharacter(from: Self.content).location
        let snippetRange = window(in: body, from: begin, around: hit, limit: 106, firstLine: false)
        let excerpt = fragment(body, range: snippetRange, leading: snippetRange.location > begin,
                               trailing: NSMaxRange(snippetRange) < body.length)
        return ResultRow(title: title.text, snippet: excerpt.text, titleMatches: title.hits, snippetMatches: excerpt.hits)
    }

    private static let content = CharacterSet.whitespacesAndNewlines.inverted
    // A narrow result cell can truncate wide glyphs well before the 52-unit title budget.
    private static let prominentStart = 16

    private static func isSpace(_ unit: UInt16) -> Bool {
        UnicodeScalar(unit).map { CharacterSet.whitespacesAndNewlines.contains($0) } ?? false
    }

    private func firstHit(in source: NSString, words: [String], from start: Int) -> NSRange? {
        var first: NSRange?
        let range = NSRange(location: start, length: source.length - start)
        for word in words {
            let hit = source.range(of: word, options: Self.options, range: range)
            if hit.location < (first?.location ?? NSNotFound) { first = hit }
        }
        return first
    }

    private func window(in source: NSString, from start: Int, around hit: NSRange?,
                        limit: Int, firstLine: Bool) -> NSRange {
        let left = max(start, (hit?.location ?? start) - 12)
        var range = NSRange(location: left, length: min(limit, source.length - left))
        if firstLine {
            let newline = source.rangeOfCharacter(from: .newlines, options: [], range: range)
            if newline.location != NSNotFound { range.length = newline.location - left }
        }
        return source.rangeOfComposedCharacterSequences(for: range)
    }

    // Only the bounded display window is normalized. Offset mapping and highlighting never
    // modify the stored text. Whitespace is replaced one UTF-16 unit at a time before trimming.
    private func fragment(_ source: NSString, range: NSRange, leading: Bool, trailing: Bool)
        -> (text: String, hits: [NSRange]) {
        let raw = source.substring(with: range) as NSString
        let first = raw.rangeOfCharacter(from: Self.content).location
        guard first != NSNotFound else { return ("", []) }
        let last = NSMaxRange(raw.rangeOfCharacter(from: Self.content, options: .backwards))
        let kept = NSRange(location: range.location + first, length: last - first)
        let chunk = source.substring(with: kept)
        let units = chunk.utf16.map { Self.isSpace($0) ? UInt16(32) : $0 }
        let display = String(decoding: units, as: UTF16.self)
        let prefix = leading ? "…" : ""
        var marks = IndexSet()
        for word in words {
            // Include the outside edges so a long term crossing either cutoff still highlights
            // its visible portion, not the decorative ellipsis.
            let overlap = (word as NSString).length * 3
            var pos = max(0, kept.location - overlap)
            let end = min(source.length, NSMaxRange(kept) + overlap)
            while pos < end {
                let hit = source.range(of: word, options: Self.options, range: NSRange(location: pos, length: end - pos))
                guard hit.location != NSNotFound, hit.length > 0 else { break }
                let visible = NSIntersectionRange(kept, hit)
                if visible.length > 0 {
                    let x = visible.location - kept.location + (leading ? 1 : 0)
                    marks.insert(integersIn: x..<(x + visible.length))
                }
                pos = NSMaxRange(hit)
            }
        }
        return (prefix + display + (trailing ? "…" : ""), marks.rangeView.map { NSRange($0) })
    }
}
