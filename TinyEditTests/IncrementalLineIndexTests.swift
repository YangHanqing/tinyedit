import AppKit
import XCTest
@testable import TinyEdit

@MainActor
final class IncrementalLineIndexTests: XCTestCase {
    private func verify(_ index: LineIndex?, matches text: String, generation: UInt64,
                        file: StaticString = #filePath, line: UInt = #line) {
        guard let index else { return XCTFail("No line index", file: file, line: line) }
        var offsets = [0]
        for (i, unit) in text.utf16.enumerated() where unit == 0x0A { offsets.append(i + 1) }
        XCTAssertEqual(index.generation, generation, file: file, line: line)
        XCTAssertEqual(index.indexedLength, text.utf16.count, file: file, line: line)
        XCTAssertEqual(index.lineCount, offsets.count, file: file, line: line)
        guard index.lineCount == offsets.count else { return }
        for (i, offset) in offsets.enumerated() {
            XCTAssertEqual(index.start(of: i + 1), offset, file: file, line: line)
            XCTAssertEqual(index.line(containing: offset), i + 1, file: file, line: line)
            if i > 0 { XCTAssertEqual(index.line(containing: offset - 1), i, file: file, line: line) }
        }
    }

    func testIndexTracksBatchedTextStorageEditsAndMixedUnicode() async throws {
        let settings = EditorSettings()
        let text = String(repeating: "a🌈\n组合e\u{301}\n", count: 1100)
        let store = BufferTextStore(id: UUID(), text: text, settings: settings)
        store.scheduleLineIndex(delay: .zero)
        try await waitForIndex(store)
        verify(store.lineIndex, matches: text, generation: 0)

        // Exercise the actual NSTextStorage delegate, with edits on both sides of a block boundary.
        let firstStorageRange = NSRange(location: 1, length: 2)
        let laterOffset = try XCTUnwrap(store.lineIndex?.start(of: 1030))
        store.textStorage.beginEditing()
        store.textStorage.replaceCharacters(in: NSRange(location: laterOffset, length: 2), with: "\n🙂")
        store.textStorage.replaceCharacters(in: firstStorageRange, with: "中")
        store.textStorage.endEditing()
        // This is already correct, before a debounce or worker can run.
        verify(store.lineIndex, matches: store.logicalString(), generation: store.generation)

        let start = try XCTUnwrap(store.lineIndex?.start(of: 1025))
        store.textStorage.replaceCharacters(in: NSRange(location: start - 1, length: 1), with: "")
        verify(store.lineIndex, matches: store.logicalString(), generation: store.generation)
        store.textStorage.replaceCharacters(in: NSRange(location: store.length, length: 0), with: "🌈\n")
        verify(store.lineIndex, matches: store.logicalString(), generation: store.generation)
    }

    func testLargeReplacementAndNewerEditPublishOnlyCurrentIndex() async throws {
        let store = BufferTextStore(id: UUID(), text: "initial\n", settings: EditorSettings())
        store.scheduleLineIndex(delay: .zero)
        try await waitForIndex(store)
        store.textStorage.replaceCharacters(in: NSRange(location: 0, length: store.length),
                                            with: String(repeating: "文本🌈\n", count: 100_000))
        // Give the previous rebuild time to leave its debounce, then supersede it.
        try await Task.sleep(for: .milliseconds(60))
        store.textStorage.replaceCharacters(in: NSRange(location: 0, length: store.length), with: "最终🌈\n")
        try await waitForIndex(store)
        verify(store.lineIndex, matches: "最终🌈\n", generation: store.generation)
        XCTAssertNil(LineIndex.build("text", generation: 0, isCancelled: { true }))
    }

    private func waitForIndex(_ store: BufferTextStore) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while store.lineIndex?.generation != store.generation, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(store.lineIndex?.generation, store.generation)
    }
}
