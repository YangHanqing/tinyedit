import AppKit
import XCTest
@testable import TinyEdit

@MainActor
final class JSONCaretIndexTests: XCTestCase {
    func testIndexedMemberAndContainerPreserveScannerSemanticsAtEveryOffset() throws {
        let documents = [
            ##"{"a":{"x":[0, {"🔑":"\u4e2d"}, []]},"url":"https://example.com/a","color":"#abcdef"}"##,
            "{ outer: [1, 2, { unfinished: \"text",
            "{\"invalid\\q\":[[1]],\"valid\":{\"key\":true}}",
            "{a:1 /* comment */ , b: [false\n// comment\n, null]}\n{\"second\": { \"x\": 0 }}",
            "[ [ [ {} ]] ]",
            ""
        ]
        for text in documents {
            let units = Array(text.utf16)
            let index = try XCTUnwrap(JSONLocator.index(units))
            XCTAssertEqual(index.marks, JSONLocator.valueMarks(in: units), text)
            for offset in 0...units.count {
                for length in 0...min(9, units.count - offset) {
                    let range = NSRange(location: offset, length: length)
                    let expected = JSONLocator.context(around: range, in: units)
                    let actual = index.context(around: range)
                    XCTAssertEqual(actual.member, expected.member, "\(text), \(range)")
                    XCTAssertEqual(actual.size, expected.size, "\(text), \(range)")
                }
            }
        }
    }

    func testIndexFindsContainingAncestorAcrossBlocksAndCooperativelyCancels() throws {
        let text = #"{"items":[0,"# + String(repeating: "1,", count: 10_000) + "2]}"
        let units = Array(text.utf16)
        let index = try XCTUnwrap(JSONLocator.index(units))
        let range = NSRange(location: 0, length: 0) // Root starts before every member.
        XCTAssertEqual(index.context(around: range).size, JSONContainerSize(count: 1, isObject: true))
        XCTAssertEqual(index.context(around: NSRange(location: 1, length: 0)).member?.pathText, "items")
        let inside = NSRange(location: 1000, length: 10)
        XCTAssertEqual(index.context(around: inside).member?.pathText, "items")
        XCTAssertEqual(index.context(around: inside).size, JSONContainerSize(count: 10_002, isObject: false))

        let largeComment = Array(("/*" + String(repeating: "a", count: 400_000) + "*/").utf16)
        var polls = 0
        XCTAssertNil(JSONLocator.index(largeComment, isCancelled: { polls += 1; return polls == 5 }))
        XCTAssertEqual(polls, 5)
    }

    func testCaretMovesReuseCurrentIndexAndEditsRefreshThroughAppKit() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("JI-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let state = AppState(root: root, autoRestore: false)
        await state.restore()
        let store = try XCTUnwrap(state.activeStore)
        let text = #"{ "first":    7, "second": [ 9 ], "many": ["# + String(repeating: "0,", count: 150_000) + "0] }"
        store.replaceLogicalText(text, recordUndo: false, settings: state.settings)
        state.host.activate(store, settings: state.settings)
        state.setLanguage(.json)
        let first = (text as NSString).range(of: "first")
        let second = (text as NSString).range(of: "9")
        state.host.textView.setSelectedRange(NSRange(location: first.location, length: 0))
        state.refreshJSONCaret()
        // Let the event loop run multiple caret movements while the index is still pending.
        for i in 0..<10 {
            let pos = i.isMultiple(of: 2) ? first.location : second.location
            state.host.textView.setSelectedRange(NSRange(location: pos, length: 0))
            try await Task.sleep(for: .milliseconds(5))
        }
        try await waitForIndex(state, store: store)
        XCTAssertEqual(state.jsonCaret?.path, "second[0]")
        XCTAssertEqual(state.jsonContainerSize, JSONContainerSize(count: 1, isObject: false))

        state.host.textView.setSelectedRange(NSRange(location: first.location, length: 0))
        XCTAssertEqual(state.jsonCaret?.path, "first") // no debounce / scan once the index exists
        XCTAssertNil(state.jsonCaretRequest)
        state.host.textView.insertText("other", replacementRange: first)
        XCTAssertNil(state.jsonCaretIndex)
        try await waitForIndex(state, store: store)
        XCTAssertEqual(state.jsonCaret?.path, "other")
        XCTAssertEqual(state.jsonContainerSize, JSONContainerSize(count: 3, isObject: true))
    }

    private func waitForIndex(_ state: AppState, store: BufferTextStore) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while state.jsonCaretIndex?.generation != store.generation, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(state.jsonCaretIndex?.generation, store.generation)
    }
}
