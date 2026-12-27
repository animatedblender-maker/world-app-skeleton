import SwiftUI

/// Case-insensitive highlight of every `query` occurrence in `text`.
enum SearchTermHighlight {
    static func attributed(
        _ text: String,
        query: String,
        foreground: Color = Theme.ink,
        highlightBackground: Color = Theme.accent.opacity(0.28),
        highlightForeground: Color = Theme.ink
    ) -> AttributedString {
        var attributed = AttributedString(text)
        attributed.foregroundColor = foreground
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard needle.count >= 1, !text.isEmpty else { return attributed }

        let ns = text as NSString
        let full = NSRange(location: 0, length: ns.length)
        var search = full
        while search.length > 0 {
            let hit = ns.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive], range: search)
            guard hit.location != NSNotFound else { break }
            if let range = Range(hit, in: text) {
                var slice = AttributedString(text[range])
                slice.foregroundColor = highlightForeground
                slice.backgroundColor = highlightBackground
                slice.inlinePresentationIntent = .stronglyEmphasized
                if let attrRange = Range(hit, in: attributed) {
                    attributed.replaceSubrange(attrRange, with: slice)
                }
            }
            let next = hit.location + max(hit.length, 1)
            guard next < ns.length else { break }
            search = NSRange(location: next, length: ns.length - next)
        }
        return attributed
    }
}

/// Plain text with search-term highlight (title / body in Masquerade search results).
struct HighlightedSearchText: View {
    let text: String
    let query: String
    var font: Font = .body
    var color: Color = Theme.ink
    var lineLimit: Int? = nil
    var multilineTextAlignment: TextAlignment = .leading

    var body: some View {
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        Group {
            if trimmedQuery.isEmpty {
                Text(text)
                    .font(font)
                    .foregroundStyle(color)
            } else {
                Text(SearchTermHighlight.attributed(text, query: trimmedQuery, foreground: color))
                    .font(font)
            }
        }
        .lineLimit(lineLimit)
        .multilineTextAlignment(multilineTextAlignment)
    }
}
