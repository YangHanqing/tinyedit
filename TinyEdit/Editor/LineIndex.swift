import Foundation

/// UTF-16 line-start index. Block-relative offsets let a local edit shift distant lines by
/// updating block origins, not by rescanning or rewriting every line in the document.
struct LineIndex: Sendable {
    private static let blockSize = 1024
    static let localEditLimit = 16 * 1024

    private struct Block: Sendable {
        var firstLine: Int    // 1-based
        var origin: Int
        var offsets: [Int]    // relative to origin; starts with zero
    }

    private(set) var generation: UInt64
    private(set) var indexedLength: Int
    private var blocks: [Block]

    static func build(_ text: String, generation: UInt64, isCancelled: () -> Bool = { false }) -> LineIndex? {
        var blocks: [Block] = []
        var block = Block(firstLine: 1, origin: 0, offsets: [0])
        var i = 0
        for u in text.utf16 {
            if i & 0xFFF == 0, isCancelled() { return nil }
            i += 1
            guard u == 0x0A else { continue }
            if block.offsets.count == blockSize {
                blocks.append(block)
                block = Block(firstLine: block.firstLine + blockSize, origin: i, offsets: [])
            }
            block.offsets.append(i - block.origin)
        }
        blocks.append(block)
        return LineIndex(generation: generation, indexedLength: i, blocks: blocks)
    }

    /// The NSTextStorage range is in the new text. Reuse line starts at the edit's left boundary;
    /// a start at the old right boundary is counted in the edited text (its LF was inside the edit).
    mutating func update(_ text: NSString, range: NSRange, delta: Int, generation: UInt64) -> Bool {
        let oldLength = range.length - delta
        guard generation == self.generation &+ 1,
              range.location >= 0, range.length <= Self.localEditLimit,
              oldLength >= 0, oldLength <= Self.localEditLimit,
              indexedLength + delta == text.length, NSMaxRange(range) <= text.length,
              range.location + oldLength <= indexedLength else { return false }

        let oldEnd = range.location + oldLength
        let first = blockIndex(containing: range.location)
        let last = blockIndex(containing: oldEnd)
        let beforeCount = blocks[first...last].reduce(0) { $0 + $1.offsets.count }
        let firstBlock = blocks[first]
        let lastBlock = blocks[last]
        var positions: [Int] = []
        for offset in firstBlock.offsets {
            let p = firstBlock.origin + offset
            if p > range.location { break }
            positions.append(p)
        }
        if range.length > 0 {
            let inserted = text.substring(with: range)
            var pos = range.location
            for u in inserted.utf16 {
                pos += 1
                if u == 0x0A { positions.append(pos) }
            }
            // Foundation can substitute unmatched UTF-16 halves. A substitution must preserve
            // offsets, otherwise use the full rebuild rather than publish an inconsistent index.
            guard pos == NSMaxRange(range) else { return false }
        }
        for offset in lastBlock.offsets where lastBlock.origin + offset > oldEnd {
            positions.append(lastBlock.origin + offset + delta)
        }

        let lineDelta = positions.count - beforeCount
        let count = (positions.count + Self.blockSize - 1) / Self.blockSize
        let blockWidth = (positions.count + count - 1) / count
        var replacements: [Block] = []
        for i in stride(from: 0, to: positions.count, by: blockWidth) {
            let origin = positions[i]
            replacements.append(Block(firstLine: firstBlock.firstLine + i, origin: origin,
                                      offsets: positions[i..<min(i + blockWidth, positions.count)].map { $0 - origin }))
        }
        blocks.replaceSubrange(first...last, with: replacements)
        if delta != 0 || lineDelta != 0 {
            for i in (first + replacements.count)..<blocks.count {
                blocks[i].origin += delta
                blocks[i].firstLine += lineDelta
            }
        }
        indexedLength = text.length
        self.generation = generation
        return true
    }

    var lineCount: Int {
        let last = blocks[blocks.count - 1]
        return last.firstLine + last.offsets.count - 1
    }

    func start(of line: Int) -> Int {
        let i = Self.lastIndex(in: blocks) { $0.firstLine <= line }
        let block = blocks[i]
        return block.origin + block.offsets[line - block.firstLine]
    }

    func line(containing offset: Int) -> Int {
        let block = blocks[blockIndex(containing: offset)]
        return block.firstLine + Self.lastIndex(in: block.offsets) { $0 <= offset - block.origin }
    }

    func isLineStart(_ offset: Int) -> Bool {
        start(of: line(containing: offset)) == offset
    }

    private func blockIndex(containing offset: Int) -> Int {
        Self.lastIndex(in: blocks) { $0.origin <= offset }
    }

    private static func lastIndex<T>(in items: [T], satisfying predicate: (T) -> Bool) -> Int {
        var lo = 0, hi = items.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if predicate(items[mid]) { lo = mid } else { hi = mid - 1 }
        }
        return lo
    }
}
