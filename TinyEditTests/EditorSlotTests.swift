import XCTest
import AppKit
@testable import TinyEdit

/// Drives the app's own window: what is tested here lives in how SwiftUI and AppKit route updates and keys.
@MainActor
final class EditorSlotTests: XCTestCase {
    private func spin(_ seconds: Double) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    func testLeavingATabWithPreviewShowsTheNewTabsText() async throws {
        let state = AppState.shared
        for _ in 0..<100 where !state.launchGateOpen { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(state.launchGateOpen)
        XCTAssertTrue(state.openTranslationTab("alpha"))
        let plain = try XCTUnwrap(state.session.selectedBufferID)
        XCTAssertTrue(state.openTranslationTab("# Title"))
        let markdown = try XCTUnwrap(state.session.selectedBufferID)
        defer { state.removeBuffer(plain); state.removeBuffer(markdown) }
        state.setLanguage(.markdown)
        state.togglePreview()
        spin(0.3)
        XCTAssertTrue(state.previewVisible)

        for _ in 0..<3 {
            state.selectTab(plain)
            spin(0.3)
            XCTAssertTrue(state.host.layoutManager.textContentManager === state.stores[plain]?.contentStorage)
            XCTAssertEqual(state.host.textView.string, "alpha")
            state.selectTab(markdown)
            spin(0.3)
            XCTAssertEqual(state.host.textView.string, "# Title")
        }
    }

    /// Preview Only covers the editor: the text view underneath must not take the keyboard until it shows again.
    func testPreviewOnlyKeepsTypingOutOfTheHiddenEditor() async throws {
        let state = AppState.shared
        for _ in 0..<100 where !state.launchGateOpen { try await Task.sleep(for: .milliseconds(50)) }
        let window = try XCTUnwrap(state.window)
        let saved = state.settings
        XCTAssertTrue(state.openTranslationTab("# Title"))
        let id = try XCTUnwrap(state.session.selectedBufferID)
        defer { state.updateSettings(saved); state.removeBuffer(id) }
        state.setLanguage(.markdown)
        spin(0.3)
        window.makeFirstResponder(state.host.textView)

        state.togglePreviewLayout()   // hidden → Preview Only
        spin(0.3)
        XCTAssertTrue(state.previewFull)
        XCTAssertFalse(window.firstResponder === state.host.textView)
        state.host.focus()
        XCTAssertFalse(window.firstResponder === state.host.textView)

        state.showGoToLine()          // acts on the text, so the editor comes back
        spin(0.3)
        XCTAssertFalse(state.previewVisible)
        XCTAssertEqual(state.settings.markdownPreviewLayout, .full, "the layout is kept for the next ⇧⌘V")
        state.hideGoToLine()
        state.togglePreview()
        spin(0.3)
        XCTAssertTrue(state.previewFull)
        state.togglePreviewLayout()   // Preview Only → side by side
        spin(0.3)
        XCTAssertTrue(state.previewVisible)
        XCTAssertFalse(state.previewFull)
        XCTAssertTrue(window.firstResponder === state.host.textView)
    }

    func testCommandPaletteFocusesSearchAndRestoresEditorAfterDismissal() async throws {
        let state = AppState.shared
        for _ in 0..<100 where !state.launchGateOpen { try await Task.sleep(for: .milliseconds(50)) }
        let window = try XCTUnwrap(state.window)
        XCTAssertTrue(state.openTranslationTab("palette focus fixture"))
        let id = try XCTUnwrap(state.session.selectedBufferID)
        defer { state.hidePalette(); state.removeBuffer(id) }
        try await Task.sleep(for: .milliseconds(300))
        let textView = state.host.textView
        let selection = NSRange(location: 0, length: 7)
        textView.setSelectedRange(selection)

        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        try await Task.sleep(for: .milliseconds(100))
        for presentation in 0..<3 {
            window.makeFirstResponder(textView)
            state.togglePalette()
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertTrue(state.paletteVisible)
            let searchEditor = try XCTUnwrap(window.firstResponder as? NSTextView)
            XCTAssertTrue(searchEditor.isFieldEditor, "Opening the palette must focus its search field")
            guard searchEditor.isFieldEditor else { return }
            XCTAssertEqual(searchEditor.string, "")
            searchEditor.insertText("base64", replacementRange: searchEditor.selectedRange())
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(searchEditor.string, "base64")
            XCTAssertEqual(textView.string, "palette focus fixture")
            XCTAssertEqual(textView.selectedRange(), selection)

            let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
                                                       modifierFlags: [], timestamp: 0,
                                                       windowNumber: window.windowNumber, context: nil,
                                                       characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                                                       isARepeat: false, keyCode: 53))
            switch presentation {
            case 0: window.sendEvent(escape)
            case 1: state.togglePalette()
            default: window.makeFirstResponder(textView)
            }
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertFalse(state.paletteVisible)
            XCTAssertTrue(window.firstResponder === textView)
        }
    }

    func testSelectionSuggestionRunsFromEditorsContextMenu() async throws {
        let state = AppState.shared
        for _ in 0..<100 where !state.launchGateOpen { try await Task.sleep(for: .milliseconds(50)) }
        let window = try XCTUnwrap(state.window)
        let input = #"{"x":1}"#
        XCTAssertTrue(state.openTranslationTab(input))
        let id = try XCTUnwrap(state.session.selectedBufferID)
        defer { state.removeBuffer(id) }

        let textView = state.host.textView
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(textView)
        try await Task.sleep(for: .milliseconds(200))
        let selection = NSRange(location: 0, length: textView.string.utf16.count)
        textView.setSelectedRange(selection)
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(state.primarySelectionAction?.id, TextTool.formatJSON.id)

        let firstCharacter = textView.firstRect(forCharacterRange: NSRange(location: 0, length: 1), actualRange: nil)
        let point = window.convertPoint(fromScreen: NSPoint(x: firstCharacter.midX, y: firstCharacter.midY))
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: point,
                                                    modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        let menu = try XCTUnwrap(textView.menu(for: event))
        let item = try XCTUnwrap(menu.items.first { $0.title == TextTool.formatJSON.title })
        let action = try XCTUnwrap(item.action)
        XCTAssertTrue(NSApp.sendAction(action, to: item.target, from: item))
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertNotEqual(textView.string, input)
        XCTAssertTrue(textView.string.contains("\n"))
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        XCTAssertNil(state.primarySelectionAction)
    }

    func testFindFocusAndMultilineReplacement() async throws {
        let state = AppState.shared
        for _ in 0..<100 where !state.launchGateOpen { try await Task.sleep(for: .milliseconds(50)) }
        let window = try XCTUnwrap(state.window)
        XCTAssertTrue(state.openTranslationTab("a,b,c"))
        let id = try XCTUnwrap(state.session.selectedBufferID)
        defer {
            state.hideFind()
            state.find.regex = false
            state.find.query = ""
            state.find.replacement = ""
            state.removeBuffer(id)
        }
        let textView = state.host.textView
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        window.makeFirstResponder(textView)
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        state.find.query = "(,)"
        state.find.regex = true
        state.showFind(replace: false)
        try await Task.sleep(for: .milliseconds(350))

        let findEditor = try XCTUnwrap(window.firstResponder as? NSTextView)
        XCTAssertTrue(findEditor.isFieldEditor)
        XCTAssertEqual(findEditor.selectedRange(), NSRange(location: 0, length: 3))
        findEditor.setSelectedRange(NSRange(location: 1, length: 0))
        state.showFind(replace: false)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(findEditor.selectedRange(), NSRange(location: 0, length: 3))

        state.find.replacement = #"$1\r\n"#
        state.showFind(replace: true)
        for _ in 0..<20 {
            if let editor = window.firstResponder as? NSTextView, editor.isFieldEditor, editor.string == #"$1\r\n"# { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let replaceEditor = try XCTUnwrap(window.firstResponder as? NSTextView)
        XCTAssertTrue(replaceEditor.isFieldEditor)
        XCTAssertEqual(replaceEditor.string, #"$1\r\n"#)
        XCTAssertEqual(replaceEditor.selectedRange(), NSRange(location: 0, length: 6))
        state.replaceAll()
        let regexReplacement = try XCTUnwrap(state.findReplaceTask)
        await regexReplacement.value
        XCTAssertEqual(textView.string, "a,\nb,\nc")

        state.find.regex = false
        state.find.query = "b"
        replaceEditor.selectAll(nil)
        replaceEditor.insertText("B", replacementRange: replaceEditor.selectedRange())
        replaceEditor.doCommand(by: #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(state.find.replacement, "B\n")

        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.setString("B\nD", forType: .string)
        replaceEditor.selectAll(nil)
        XCTAssertTrue(replaceEditor.readSelection(from: pasteboard))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(state.find.replacement, "B\nD")
        state.replaceAll()
        let literalReplacement = try XCTUnwrap(state.findReplaceTask)
        await literalReplacement.value
        XCTAssertEqual(textView.string, "a,\nB\nD,\nc")
    }

    /// Edit ▸ Undo / Redo send `undo:` / `redo:` to the first responder. The window answers them with its
    /// own manager, not the buffer's, so ⌘Z does nothing unless the text view answers first. Tests have no key
    /// window, so this walks the responder chain from the first responder, as the menu does.
    func testUndoAndRedoActionsReachTheBuffersManager() async throws {
        let state = AppState.shared
        for _ in 0..<100 where !state.launchGateOpen { try await Task.sleep(for: .milliseconds(50)) }
        let window = try XCTUnwrap(state.window)
        XCTAssertTrue(state.openTranslationTab(""))
        let id = try XCTUnwrap(state.session.selectedBufferID)
        defer { state.removeBuffer(id) }
        spin(0.3)
        let textView = state.host.textView
        window.makeFirstResponder(textView)
        let undo = NSMenuItem(title: "Undo", action: #selector(EditorTextView.undo(_:)), keyEquivalent: "z")
        let redo = NSMenuItem(title: "Redo", action: #selector(EditorTextView.redo(_:)), keyEquivalent: "Z")

        textView.insertText("hello", replacementRange: textView.selectedRange())
        spin(0.1)
        XCTAssertTrue(textView.validateUserInterfaceItem(undo))
        let responder = try XCTUnwrap(window.firstResponder)
        XCTAssertTrue(responder.tryToPerform(#selector(EditorTextView.undo(_:)), with: undo))
        XCTAssertEqual(textView.string, "")
        XCTAssertTrue(textView.validateUserInterfaceItem(redo))
        XCTAssertTrue(responder.tryToPerform(#selector(EditorTextView.redo(_:)), with: redo))
        XCTAssertEqual(textView.string, "hello")
    }
}
