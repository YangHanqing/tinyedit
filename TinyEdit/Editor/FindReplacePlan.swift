import Foundation

/// One contiguous edit covering all original matches, with intervening text preserved. Search,
/// template expansion and construction never touch the live text storage or collect all matches.
struct FindReplacePlan: Sendable {
    let range: NSRange
    let text: String
    let insertedLength: Int
    let count: Int
    let selections: [NSRange]

    static func build(text: String, query: String, replacement: String, caseSensitive: Bool,
                      regex: Bool, selections: [NSRange]) -> FindReplacePlan? {
        guard !query.isEmpty, !Task.isCancelled else { return nil }
        let source = text as NSString
        let template = FindPattern.replacementTemplate(replacement, regex: regex)
        var builder = Builder(source: source, selections: selections)
        if regex {
            guard let expression = FindPattern.regex(query, caseSensitive: caseSensitive) else { return nil }
            expression.enumerateMatches(in: text, options: [.reportProgress],
                                        range: NSRange(location: 0, length: source.length)) { match, _, stop in
                if Task.isCancelled { stop.pointee = true; return }
                guard let match, match.range.length > 0 else { return } // same rule as Find
                let value = expression.replacementString(for: match, in: text, offset: 0, template: template)
                builder.append(match.range, replacingWith: value)
            }
        } else {
            let options: NSString.CompareOptions = caseSensitive ? [.literal] : [.literal, .caseInsensitive]
            let replacementLength = (template as NSString).length
            var from = 0
            while from <= source.length, !Task.isCancelled {
                let match = source.range(of: query, options: options, range: NSRange(location: from, length: source.length - from))
                guard match.location != NSNotFound else { break }
                builder.append(match, replacingWith: template, length: replacementLength)
                from = match.location + max(match.length, 1)
            }
        }
        return Task.isCancelled ? nil : builder.finish()
    }

    /// If the user moved the selection while searching, keep offsets outside the changed range exact,
    /// and keep offsets within it as close to their original position as the replacement allows.
    func projectMovedSelection(_ selected: NSRange) -> NSRange {
        func project(_ offset: Int) -> Int {
            if offset <= range.location { return offset }
            if offset >= NSMaxRange(range) { return offset + insertedLength - range.length }
            return min(offset, range.location + insertedLength)
        }
        let start = project(selected.location)
        return NSRange(location: start, length: project(NSMaxRange(selected)) - start)
    }

    private struct Builder {
        let source: NSString
        let endpoints: [(offset: Int, index: Int)]
        var projected: [Int]
        var nextEndpoint = 0
        let output = NSMutableString(capacity: 0)
        var first: Int?
        var lastEnd = 0
        var count = 0
        var delta = 0

        init(source: NSString, selections: [NSRange]) {
            self.source = source
            let offsets = selections.flatMap { [$0.location, NSMaxRange($0)] }
            projected = offsets
            endpoints = offsets.enumerated().map { (offset: $0.element, index: $0.offset) }.sorted { $0.offset < $1.offset }
        }

        mutating func append(_ match: NSRange, replacingWith replacement: String, length: Int? = nil) {
            if first == nil { first = match.location; lastEnd = match.location }
            if match.location > lastEnd {
                output.append(source.substring(with: NSRange(location: lastEnd, length: match.location - lastEnd)))
            }
            output.append(replacement)
            lastEnd = NSMaxRange(match)
            while nextEndpoint < endpoints.count, endpoints[nextEndpoint].offset < lastEnd {
                let point = endpoints[nextEndpoint]
                projected[point.index] = min(point.offset, match.location) + delta
                nextEndpoint += 1
            }
            delta += (length ?? (replacement as NSString).length) - match.length
            count += 1
        }

        func finish() -> FindReplacePlan? {
            guard let first else { return nil }
            var offsets = projected
            for point in endpoints[nextEndpoint...] { offsets[point.index] = point.offset + delta }
            let selections = stride(from: 0, to: offsets.count, by: 2).map { i in
                NSRange(location: offsets[i], length: offsets[i + 1] - offsets[i])
            }
            return FindReplacePlan(range: NSRange(location: first, length: lastEnd - first), text: output as String,
                                   insertedLength: output.length, count: count, selections: selections)
        }
    }
}
