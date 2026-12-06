import Foundation

/// Regular-expression find, shared by the editor and large files: `^` and `$` match at line breaks, and a
/// match of nothing (`^`, `a*`) is not a match, so Next always moves and counts mean something.
enum FindPattern {
    nonisolated static func regex(_ pattern: String, caseSensitive: Bool) -> NSRegularExpression? {
        try? NSRegularExpression(pattern: pattern, options: caseSensitive ? [.anchorsMatchLines] : [.anchorsMatchLines, .caseInsensitive])
    }

    nonisolated static func matches(_ regex: NSRegularExpression, in text: NSString, range: NSRange? = nil,
                                    limit: Int = .max, isCancelled: @Sendable () -> Bool = { false }) -> [NSTextCheckingResult] {
        var out: [NSTextCheckingResult] = []
        let target = range ?? NSRange(location: 0, length: text.length)
        regex.enumerateMatches(in: text as String, options: [.reportProgress], range: target) { m, _, stop in
            if isCancelled() { stop.pointee = true; return }
            guard let m, m.range.length > 0 else { return }
            out.append(m)
            if out.count >= limit { stop.pointee = true }
        }
        return out
    }

    /// The last non-empty match in `range` without retaining all earlier `NSTextCheckingResult` objects.
    nonisolated static func lastMatch(_ regex: NSRegularExpression, in text: NSString, range: NSRange? = nil,
                                      isCancelled: @Sendable () -> Bool = { false }) -> NSRange? {
        var last: NSRange?
        let target = range ?? NSRange(location: 0, length: text.length)
        regex.enumerateMatches(in: text as String, options: [.reportProgress], range: target) { m, _, stop in
            if isCancelled() { stop.pointee = true; return }
            guard let m, m.range.length > 0 else { return }
            last = m.range
        }
        return isCancelled() ? nil : last
    }

    nonisolated static func ranges(_ regex: NSRegularExpression, in text: NSString) -> [NSRange] {
        matches(regex, in: text).map(\.range)
    }

    /// Translate typed escapes before expanding capture groups, so captured text is never reinterpreted.
    nonisolated static func replacementTemplate(_ input: String, regex: Bool) -> String {
        let text = LineEnding.normalizeToLF(input)
        guard regex, text.contains("\\") else { return text }
        var result = ""
        var characters = text.makeIterator()
        while let character = characters.next() {
            guard character == "\\" else {
                result.append(character)
                continue
            }
            guard let escaped = characters.next() else {
                result += "\\\\"
                break
            }
            switch escaped {
            case "n": result += "\n"
            case "t": result += "\t"
            case "r":
                result += "\n"
                // Treat the two typed escapes \\r\\n as one editor newline.
                var lookahead = characters
                if lookahead.next() == "\\", lookahead.next() == "n" { characters = lookahead }
            default:
                result.append("\\")
                result.append(escaped)
            }
        }
        return result
    }

    /// `text` with the matches at `ranges` replaced by the template (`$1`; `\$` for a dollar sign).
    nonisolated static func replacing(_ regex: NSRegularExpression, in text: NSString, ranges: [NSRange],
                                      template: String) -> String {
        let out = NSMutableString(string: text)
        for r in ranges.reversed() {
            guard let m = regex.firstMatch(in: text as String, options: [.withTransparentBounds], range: r),
                  m.range == r else { continue }
            out.replaceCharacters(in: r, with: regex.replacementString(for: m, in: text as String, offset: 0, template: template))
        }
        return out as String
    }
}

enum FindMatches {
    /// Counting stops here; the card then shows "9999+".
    static let limit = 9_999

    /// Every non-overlapping match, in document order.
    nonisolated static func ranges(of query: String, in text: NSString, caseSensitive: Bool, regex: Bool = false,
                                   limit: Int = limit, isCancelled: @Sendable () -> Bool = { false }) -> (ranges: [NSRange], capped: Bool) {
        guard !query.isEmpty else { return ([], false) }
        if regex {
            guard let re = FindPattern.regex(query, caseSensitive: caseSensitive) else { return ([], false) }
            let found = FindPattern.matches(re, in: text, limit: limit + 1, isCancelled: isCancelled).map(\.range)
            return (Array(found.prefix(limit)), found.count > limit)
        }
        let options: NSString.CompareOptions = caseSensitive ? [.literal] : [.literal, .caseInsensitive]
        var ranges: [NSRange] = []
        var from = 0
        while from < text.length {
            if isCancelled() { return ([], false) }
            let r = text.range(of: query, options: options, range: NSRange(location: from, length: text.length - from))
            if r.location == NSNotFound { break }
            if ranges.count == limit { return (ranges, true) }
            ranges.append(r)
            from = NSMaxRange(r)
        }
        return (ranges, false)
    }

    /// Index of the match equal to `selection`, by binary search over the sorted ranges.
    static func index(of selection: NSRange, in ranges: [NSRange]) -> Int? {
        var lo = 0, hi = ranges.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if ranges[mid].location < selection.location { lo = mid + 1 } else { hi = mid }
        }
        return lo < ranges.count && ranges[lo] == selection ? lo : nil
    }

    /// The first match at or after `location`, wrapping to the first one.
    static func firstIndex(atOrAfter location: Int, in ranges: [NSRange]) -> Int? {
        guard !ranges.isEmpty else { return nil }
        return ranges.firstIndex { $0.location >= location } ?? 0
    }
}
