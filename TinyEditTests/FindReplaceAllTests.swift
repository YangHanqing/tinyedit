import AppKit
import XCTest
@testable import TinyEdit

@MainActor
final class FindReplaceAllTests: XCTestCase {
    private func makeEditor(_ text: String) async throws -> AppState {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("FindReplaceAll-\(UUID().uuidString)")
        let state = AppState(root: root, autoRestore: false)
        addTeardownBlock { @MainActor in
            await state.performFlush()
            try? FileManager.default.removeItem(at: root)
        }
        await state.restore()
        let store = try XCTUnwrap(state.activeStore)
        store.replaceLogicalText(text, recordUndo: false, settings: state.settings)
        state.host.activate(store, settings: state.settings)
        state.showFind(replace: true)
        return state
    }

    private func replaceAll(_ state: AppState) async throws {
        state.replaceAll()
        let work = try XCTUnwrap(state.findReplaceTask)
        await work.value
    }

    func testReplaceAllInEditorBeyondFindCountLimitIsOneUndo() async throws {
        let original = String(repeating: "Apple banana\n", count: 12_000) + "tail"
        let expected = String(repeating: "X banana\n", count: 12_000) + "tail"
        let state = try await makeEditor(original)
        let store = try XCTUnwrap(state.activeStore)
        let tv = state.host.textView
        tv.setSelectedRange(NSRange(location: store.length, length: 0))
        state.find.query = "apple"
        state.find.caseSensitive = false
        state.find.replacement = "X"
        let before = store.generation
        try await replaceAll(state)
        XCTAssertEqual(store.logicalString(), expected)
        XCTAssertEqual(store.generation, before + 1, "Apply as one character edit, not one per match")
        XCTAssertEqual(tv.selectedRange(), NSRange(location: store.length, length: 0))
        store.undoManager.undo()
        XCTAssertEqual(store.logicalString(), original)
        XCTAssertFalse(store.undoManager.canUndo)
        store.undoManager.redo()
        XCTAssertEqual(store.logicalString(), expected)
    }

    func testReplaceAllPreservesRegexCaptureEscapesAndSelection() async throws {
        let state = try await makeEditor("🙂 a1,a2\na3!")
        let tv = state.host.textView
        tv.setSelectedRange(NSRange(location: 3, length: 2))
        state.find.regex = true
        state.find.query = #"(?<=\s)a(\d)|(?<=,)a(\d)"#
        state.find.replacement = #"$1$2\r\n"#
        try await replaceAll(state)
        XCTAssertEqual(state.activeStore?.logicalString(), "🙂 1\n,2\n\n3\n!")
        XCTAssertEqual(tv.selectedRange(), NSRange(location: 3, length: 2))
    }

    func testReplaceAllSkipsZeroWidthMatchesAndKeepsUnmatchedText() async throws {
        let state = try await makeEditor("catcat\n0\ncat\n")
        state.find.regex = true
        state.find.query = #"^|cat"#
        state.find.replacement = "X"
        try await replaceAll(state)
        XCTAssertEqual(state.activeStore?.logicalString(), "catX\n0\ncat\n")
    }

    func testReplaceAllDoesNotOverwriteAnEditAfterSnapshot() async throws {
        let state = try await makeEditor("a cat")
        let store = try XCTUnwrap(state.activeStore)
        state.find.query = "cat"
        state.find.replacement = "dog"
        state.replaceAll()
        let work = try XCTUnwrap(state.findReplaceTask)
        store.textStorage.replaceCharacters(in: NSRange(location: 0, length: 1), with: "the")
        await work.value
        XCTAssertEqual(store.logicalString(), "the cat")
    }

    func testReplaceAllDoesNotWriteAfterFindChangesOrCloses() async throws {
        let state = try await makeEditor("a cat")
        state.find.query = "cat"
        state.find.replacement = "dog"
        state.replaceAll()
        let changed = try XCTUnwrap(state.findReplaceTask)
        state.find.replacement = "bird"
        state.find.replacement = "dog" // The old request stays invalid even though the text is back.
        await changed.value
        XCTAssertEqual(state.activeStore?.logicalString(), "a cat")
        state.replaceAll()
        let closed = try XCTUnwrap(state.findReplaceTask)
        state.hideFind()
        await closed.value
        XCTAssertEqual(state.activeStore?.logicalString(), "a cat")
    }

    func testReplaceAllDoesNotWriteAfterSwitchingThroughAnotherTab() async throws {
        let state = try await makeEditor("a cat")
        let store = try XCTUnwrap(state.activeStore)
        state.find.query = "cat"
        state.find.replacement = "dog"
        state.replaceAll()
        let work = try XCTUnwrap(state.findReplaceTask)
        XCTAssertTrue(state.newTab())
        state.selectTab(store.id)
        await work.value
        XCTAssertEqual(store.logicalString(), "a cat")
    }

    func testReplaceAllDoesNotWriteIfEditorBecomesReadOnly() async throws {
        let state = try await makeEditor("a cat")
        state.find.query = "cat"
        state.find.replacement = "dog"
        state.replaceAll()
        let work = try XCTUnwrap(state.findReplaceTask)
        state.host.textView.isEditable = false
        await work.value
        XCTAssertEqual(state.activeStore?.logicalString(), "a cat")
    }
}
