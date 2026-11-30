import Foundation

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
}
