import XCTest
import AppKit
@testable import TinyEdit

/// Drives real AppState instances against a temp root: recovery, restore, open, save, conflicts.
@MainActor
final class AppStateIntegrationTests: XCTestCase {
    var root: URL!
    var files: URL!

    override func setUpWithError() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("TinyEditIT-\(UUID().uuidString)")
        root = base.appendingPathComponent("root")
        files = base.appendingPathComponent("files")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }

    private func launch() async -> AppState {
        let s = AppState(root: root, autoRestore: false)
        await s.restore()
        return s
    }

    private func type(_ text: String, into s: AppState, at id: UUID? = nil) {
        let store = s.stores[id ?? s.session.selectedBufferID!]!
        store.textStorage.replaceCharacters(in: NSRange(location: store.length, length: 0), with: text)
    }

    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<250 where !condition() { try? await Task.sleep(for: .milliseconds(20)) }
    }

    /// The diagnostic report describes tabs by language and size, never by name, folder or text.
    func testDiagnosticReportLeaksNoNamesPathsOrText() async throws {
        let f = files.appendingPathComponent("quarterly-plan.md")
        try Data("# Salaries\n\nconfidential-figure\n".utf8).write(to: f)
        let a = await launch()
        await a.openURLsAsync([f])
        a.newTabInWindow()
        type("untitled-secret", into: a)
        let written = await DiagnosticReport.write(windows: [a])
        let report = try String(contentsOf: try XCTUnwrap(written), encoding: .utf8)
        XCTAssertTrue(report.contains("markdown"))
        for secret in ["quarterly-plan", "Salaries", "confidential-figure", "untitled-secret", files.deletingLastPathComponent().lastPathComponent] {
            XCTAssertFalse(report.contains(secret), secret)
        }
    }

    /// A large-file tab: edits are only in the session until Save, survive a relaunch (checked against the file
    /// again before they apply), are streamed into the file on Save, and an append shows up without a reload.
    func testLargeFileEditsSurviveRelaunchAndSaveWritesThem() async throws {
        let f = files.appendingPathComponent("app.log")
        try Data("one\ntwo\nthree\n".utf8).write(to: f)
        let a = await launch()
        await a.openURLsAsync([f], mode: .large)
        let id = try XCTUnwrap(a.session.selectedBufferID)
        let doc = try XCTUnwrap(a.largeFiles[id])
        XCTAssertNil(a.stores[id])
        await waitUntil { doc.progress.complete }
        XCTAssertTrue(doc.replaceRows(1...1, with: "TWO\n2", actionName: "Edit"))
        XCTAssertTrue(a.session.buffers[id]!.dirty)
        XCTAssertEqual(try String(contentsOf: f, encoding: .utf8), "one\ntwo\nthree\n")
        await a.performFlush()

        let b = await launch()
        let restored = try XCTUnwrap(b.largeFiles[id])
        await waitUntil { restored.progress.complete && restored.pendingEdits == nil }
        XCTAssertEqual(restored.edits.count, 1)
        XCTAssertEqual((0..<4).compactMap { restored.visibleRow($0)?.text }, ["one", "TWO", "2", "three"])
        let saved = await b.saveFlow(id)
        XCTAssertTrue(saved)
        XCTAssertEqual(try String(contentsOf: f, encoding: .utf8), "one\nTWO\n2\nthree\n")
        XCTAssertFalse(b.session.buffers[id]!.dirty)
        await waitUntil { restored.progress.complete }

        let handle = try FileHandle(forWritingTo: f)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("four\n".utf8))
        try handle.close()
        await b.largeFileDiskChanged(id)
        await waitUntil { restored.progress.complete && restored.progress.lines == 6 }
        XCTAssertEqual(restored.visibleRow(4)?.text, "four")
        XCTAssertEqual(b.session.buffers[id]?.conflict, ConflictState.none)
    }

    /// A log written more often than the disk check runs is read on while it is written, never read again from
    /// scratch, and an open filter and count take in only the new lines, keeping the place in the list.
    func testGrowingLargeFileIsReadOnWhileWrittenAndKeepsTheFilter() async throws {
        let f = files.appendingPathComponent("live.log")
        try Data((0..<2000).map { $0 % 10 == 0 ? "ERROR \($0)\n" : "INFO \($0)\n" }.joined().utf8).write(to: f)
        let a = await launch()
        await a.openURLsAsync([f], mode: .large)
        let id = try XCTUnwrap(a.session.selectedBufferID)
        let doc = try XCTUnwrap(a.largeFiles[id])
        await waitUntil { doc.progress.complete }
        doc.highlightsMatches = true
        doc.setQuery("ERROR", caseSensitive: true, regex: false)
        doc.setFilter(true)
        await waitUntil { doc.filterRows?.count == 200 && a.find.matchCount == 200 }
        XCTAssertEqual(a.find.matchCount, 200)
        doc.anchor = LargeFilePosition(row: 5, column: 0)
        doc.head = doc.anchor
        let index = doc.index

        let handle = try FileHandle(forWritingTo: f)
        var readWhileWriting = false
        for i in 0..<30 {   // every 50 ms, more often than the 300 ms check
            try handle.seekToEnd()
            try handle.write(contentsOf: Data("ERROR live \(i)\n".utf8))
            try await Task.sleep(for: .milliseconds(50))
            if i > 15, doc.progress.lines > 2001 { readWhileWriting = true }
        }
        try handle.close()
        XCTAssertTrue(readWhileWriting)
        await waitUntil { doc.progress.complete && doc.filterRows?.count == 230 && a.find.matchCount == 230 }
        XCTAssertEqual(doc.filterRows?.count, 230)
        XCTAssertEqual(a.find.matchCount, 230)
        XCTAssertTrue(doc.index === index, "read on from the old end, not from scratch")
        XCTAssertEqual(doc.anchor?.row, 5)
        XCTAssertEqual(a.session.buffers[id]?.conflict, ConflictState.none)
    }

    func testLargeFileRegexFindAndReplaceKeepsPhysicalLineBoundaries() async throws {
        let split = LargeFileRowSplitter.maxRowBytes
        let prefix = String(repeating: "x", count: split - 2)
        let original = prefix + "NOTICE!\r\nMARK at line start\r\n"
        let f = files.appendingPathComponent("long.log")
        try Data(original.utf8).write(to: f)
        let a = await launch()
        await a.openURLsAsync([f], mode: .large)
        let id = try XCTUnwrap(a.session.selectedBufferID)
        let doc = try XCTUnwrap(a.largeFiles[id])
        await waitUntil { doc.progress.complete }
        XCTAssertTrue(doc.progress.hasSplitLines)

        a.showFind(replace: true)
        a.find.caseSensitive = true
        a.find.regex = true
        // TICE starts a display piece, not a line. The match after the real CRLF is valid.
        a.find.query = "^TICE|^MARK|NO$"
        a.findQueryChanged()
        await waitUntil { a.find.matchCount == 1 }
        XCTAssertEqual(a.find.matchCount, 1)
        let anchorFound = await doc.find(forward: true)
        XCTAssertTrue(anchorFound)
        XCTAssertEqual(doc.selectedText(), "MARK")

        a.find.query = "NO(TICE)"
        a.find.replacement = "WARN-$1"
        a.findQueryChanged()
        await waitUntil { a.find.matchCount == 1 }
        let crossFound = await doc.find(forward: true)
        XCTAssertTrue(crossFound)
        XCTAssertEqual(doc.anchor?.row, 0)
        XCTAssertEqual(doc.head?.row, 1)
        XCTAssertEqual(doc.selectedText(), "NOTICE")
        XCTAssertTrue(doc.selectionReplacementNeedsReplaceAll)

        a.largeReplaceAll()
        await waitUntil { doc.hasEdits }
        XCTAssertTrue(doc.hasEdits)
        XCTAssertEqual(try String(contentsOf: f, encoding: .utf8), original)
        let saved = await a.saveFlow(id)
        XCTAssertTrue(saved)
        XCTAssertEqual(try String(contentsOf: f, encoding: .utf8), prefix + "WARN-TICE!\r\nMARK at line start\r\n")
    }

    func testLargeFileLiteralAcrossDisplayPiecesStreamsAnExactCopy() async throws {
        let prefix = String(repeating: "a", count: LargeFileRowSplitter.maxRowBytes - 2)
        let original = prefix + "NOTICE\nNOTICE\n"
        let f = files.appendingPathComponent("split.log")
        let copy = files.appendingPathComponent("replacement.log")
        try Data(original.utf8).write(to: f)
        let a = await launch()
        await a.openURLsAsync([f], mode: .large)
        let doc = try XCTUnwrap(a.activeLargeFile)
        await waitUntil { doc.progress.complete }
        a.showFind(replace: true)
        a.find.regex = false
        a.find.caseSensitive = true
        a.find.query = "NOTICE"
        a.findQueryChanged()
        await waitUntil { a.find.matchCount == 2 }
        XCTAssertEqual(a.find.matchCount, 2)
        let found = await doc.find(forward: true)
        XCTAssertTrue(found)
        XCTAssertEqual(doc.selectedText(), "NOTICE")
        XCTAssertTrue(doc.selectionReplacementNeedsReplaceAll)
        let plan = await doc.replaceAllEdits(with: "WARN")
        XCTAssertEqual(plan, .streaming(crossesDisplayPieces: true))
        let query = try XCTUnwrap(doc.query)
        let save = await doc.save(to: copy, overwrite: false, presenter: nil,
                                  replacement: LargeFileReplacement(query: query, bytes: Data("WARN".utf8)))
        guard case .success = save else { return XCTFail("streaming replacement failed: \(save)") }
        XCTAssertEqual(try String(contentsOf: f, encoding: .utf8), original)
        XCTAssertEqual(try String(contentsOf: copy, encoding: .utf8), prefix + "WARN\nWARN\n")
    }

    func testOversizePhysicalLinePreventsPartialRegexReplaceAll() async throws {
        let original = String(repeating: "x", count: LargeFilePhysicalLine.byteLimit + 10) + "MARK\nMARK\n"
        let f = files.appendingPathComponent("oversize.log")
        try Data(original.utf8).write(to: f)
        let a = await launch()
        await a.openURLsAsync([f], mode: .large)
        let doc = try XCTUnwrap(a.activeLargeFile)
        await waitUntil { doc.progress.complete }
        a.showFind(replace: true)
        a.find.regex = true
        a.find.query = "MARK"
        a.findQueryChanged()
        await waitUntil { a.find.matchCount == 1 }
        XCTAssertEqual(a.find.matchCount, 1)
        let plan = await doc.replaceAllEdits(with: "WARN")
        XCTAssertEqual(plan, .unsupportedPhysicalLine)
        XCTAssertFalse(doc.hasEdits)
        XCTAssertEqual(try String(contentsOf: f, encoding: .utf8), original)
    }

    func testFindHighlightsFollowViewportAndClearWhenSearchCloses() async throws {
        let a = await launch()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = a.host.scrollView
        a.host.activate(try XCTUnwrap(a.activeStore), settings: a.settings)
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        let textView = a.host.textView
        let line = "let value = 42 // needle\n"
        type(String(repeating: line, count: 12_000), into: a)
        a.setLanguage(.swift)
        window.layoutIfNeeded()
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        a.host.reveal(offset: 0)
        a.showFind(replace: false)
        a.find.query = "needle"
        a.findQueryChanged()
        await waitUntil { a.find.capped && !textView.currentDecorations.currentFindMatch.isEmpty }
        XCTAssertEqual(a.find.matchCount, 9_999)
        let first = try XCTUnwrap(textView.currentDecorations.currentFindMatch.first)
        XCTAssertTrue(first.intersects(textView.visibleRect))
        XCTAssertFalse(textView.currentDecorations.findMatches.isEmpty)

        let farOffset = line.utf16.count * 600
        a.host.reveal(offset: farOffset)
        await waitUntil { textView.currentDecorations.findMatches.first.map { $0.minY > first.maxY } == true }
        let far = try XCTUnwrap(textView.currentDecorations.findMatches.first)
        XCTAssertGreaterThan(far.minY, first.maxY)
        XCTAssertTrue(far.intersects(textView.visibleRect))
        XCTAssertTrue(textView.currentDecorations.currentFindMatch.isEmpty)
        XCTAssertEqual(a.find.matchCount, 9_999)

        a.hideFind()
        await waitUntil { textView.currentDecorations.findMatches.isEmpty }
        XCTAssertTrue(textView.currentDecorations.findMatches.isEmpty)
        XCTAssertNil(a.find.matchCount)
    }

    func testFreshLaunchHasOneUntitledAndGateOpen() async {
        let s = await launch()
        XCTAssertTrue(s.launchGateOpen)
        XCTAssertEqual(s.session.orderedBuffers.map(\.title), ["Untitled"])
    }

    func testFiveUntitledTabsSurviveQuitAndRelaunch() async {
        let a = await launch()
        type("one", into: a)
        for i in 2...5 { a.newTab(); type("text \(i)", into: a) }
        let order = a.session.tabOrder
        let selected = a.session.selectedBufferID
        await a.performFlush()

        let b = await launch()
        XCTAssertEqual(b.session.tabOrder, order)
        XCTAssertEqual(b.session.selectedBufferID, selected)
        XCTAssertEqual(b.stores[order[0]]?.logicalString(), "one")
        XCTAssertEqual(b.stores[order[4]]?.logicalString(), "text 5")
        XCTAssertTrue(b.session.buffers[order[0]]!.dirty)
    }

    /// Finder's New Text File: the launch's empty tab takes the first folder, a second link adds a tab, the folder
    /// survives relaunch, and a link that is not exactly ours opens nothing.
    func testFinderNewTextFileLinkOpensATabThatSavesThere() async throws {
        let scheme = try XCTUnwrap(FinderMenu.scheme)
        let a = await launch()
        let first = try XCTUnwrap(FinderMenu.link(directory: files, scheme: scheme))
        await a.openURLsAsync([first])
        XCTAssertEqual(a.session.orderedBuffers.map(\.saveDirectory), [files.standardizedFileURL.path])
        type("draft", into: a)
        await a.openURLsAsync([first, URL(string: "\(scheme)://new-text-file?dir=relative")!,
                               URL(string: "other://new-text-file?dir=/tmp")!])
        XCTAssertEqual(a.session.tabOrder.count, 2)
        await a.performFlush()

        let b = await launch()
        XCTAssertEqual(b.session.orderedBuffers.map(\.saveDirectory), [files.standardizedFileURL.path, files.standardizedFileURL.path])
        XCTAssertEqual(b.stores[b.session.tabOrder[0]]?.logicalString(), "draft")
    }

    func testDirtyFileSurvivesRelaunchAndDiskIsUntouched() async throws {
        let f = files.appendingPathComponent("config.json")
        try Data("{}".utf8).write(to: f)
        let mtime = try FileManager.default.attributesOfItem(atPath: f.path)[.modificationDate] as! Date

        let a = await launch()
        await a.openURLsAsync([f])
        let id = a.session.selectedBufferID!
        XCTAssertEqual(a.session.buffers[id]?.title, "config.json")
        XCTAssertFalse(a.session.buffers[id]!.dirty)             // a non-empty opened file is clean
        type("\n// edit", into: a)
        XCTAssertTrue(a.session.buffers[id]!.dirty)              // dirty on the keystroke
        await a.performFlush()

        let b = await launch()
        XCTAssertEqual(b.stores[id]?.logicalString(), "{}\n// edit")
        XCTAssertTrue(b.session.buffers[id]!.dirty)
        XCTAssertEqual(b.session.buffers[id]?.conflict, ConflictState.none)
        XCTAssertEqual(try String(contentsOf: f, encoding: .utf8), "{}")
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: f.path)[.modificationDate] as! Date, mtime)
    }

    func testInvalidUTF8IsRejectedWithoutBuffer() async throws {
        let f = files.appendingPathComponent("bin.dat")
        try Data([0xC3, 0x28, 0xFF]).write(to: f)
        let s = await launch()
        await s.openURLsAsync([f])
        XCTAssertEqual(s.session.tabOrder.count, 1)
        XCTAssertEqual(s.toast?.text, String(localized: "Could not open file"))
    }

    func testSaveWritesBytesPreservesCRLFAndClearsDirty() async throws {
        let f = files.appendingPathComponent("w.txt")
        try Data("a\r\nb\r\n".utf8).write(to: f)
        let s = await launch()
        await s.openURLsAsync([f])
        let id = s.session.selectedBufferID!
        XCTAssertEqual(s.session.buffers[id]?.lineEnding, .crlf)
        XCTAssertEqual(s.stores[id]?.logicalString(), "a\nb\n")
        type("c\n", into: s)
        let out = await s.performSave(id: id, url: f, overwrite: false, presenter: s.monitors[id])
        XCTAssertEqual(out, .saved)
        XCTAssertEqual(try Data(contentsOf: f), Data("a\r\nb\r\nc\r\n".utf8))
        XCTAssertFalse(s.session.buffers[id]!.dirty)
    }

    func testGBKFileOpensAndConvertsToUTF8OnlyWhenAsked() async throws {
        let f = files.appendingPathComponent("gbk.txt")
        let gbk = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GBK_95.rawValue)))
        let bytes = try XCTUnwrap("第一行\r\n第二行\r\n".data(using: gbk))
        try bytes.write(to: f)
        let s = await launch()
        await s.openURLsAsync([f])
        let id = s.session.selectedBufferID!
        XCTAssertEqual(s.session.buffers[id]?.encoding, .gb18030)
        XCTAssertEqual(s.stores[id]?.logicalString(), "第一行\n第二行\n")

        let saved = await s.saveWithAsync(id, encoding: .utf8, lineEnding: .lf)
        XCTAssertTrue(saved)
        XCTAssertEqual(try Data(contentsOf: f), Data("第一行\n第二行\n".utf8))
        XCTAssertEqual(s.status.encoding, .utf8)
        XCTAssertFalse(s.session.buffers[id]!.dirty)
    }

    func testExecutableBitSurvivesSaveOrWarns() async throws {
        let f = files.appendingPathComponent("run.sh")
        try Data("#!/bin/sh\n".utf8).write(to: f)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: f.path)
        let s = await launch()
        await s.openURLsAsync([f])
        let id = s.session.selectedBufferID!
        type("echo hi\n", into: s)
        _ = await s.performSave(id: id, url: f, overwrite: false, presenter: s.monitors[id])
        let mode = (try FileManager.default.attributesOfItem(atPath: f.path)[.posixPermissions] as! NSNumber).intValue
        XCTAssertNotEqual(mode & 0o111, 0)
        XCTAssertEqual(try String(contentsOf: f, encoding: .utf8), "#!/bin/sh\necho hi\n")
    }

    func testExternalChangeOnCleanBufferWaitsForUserToReload() async throws {
        let f = files.appendingPathComponent("c.txt")
        try Data("one".utf8).write(to: f)
        let s = await launch()
        await s.openURLsAsync([f])
        let id = s.session.selectedBufferID!
        try Data("two".utf8).write(to: f)
        let ack = s.session.buffers[id]?.diskContentHash
        await s.handleExternalChange(id)
        XCTAssertEqual(s.stores[id]?.logicalString(), "one")
        XCTAssertEqual(s.session.buffers[id]?.diskContentHash, ack)
        XCTAssertEqual(s.session.buffers[id]?.conflict, .external)
        XCTAssertNotNil(s.banner)
        let reload = try XCTUnwrap(s.applyConflictAction(.reloadFromDisk) { _ in
            XCTFail("Clean tabs must reload without a discard prompt")
            return .alertFirstButtonReturn
        })
        await reload.value
        XCTAssertEqual(s.stores[id]?.logicalString(), "two")
        XCTAssertFalse(s.session.buffers[id]!.dirty)
        XCTAssertEqual(s.session.buffers[id]?.conflict, ConflictState.none)
    }

    func testCancelReloadOfDirtyTabKeepsTextUndoAndConflictRecovery() async throws {
        let f = files.appendingPathComponent("cancel-reload.txt")
        try Data("one".utf8).write(to: f)
        let s = await launch()
        await s.openURLsAsync([f])
        let id = try XCTUnwrap(s.session.selectedBufferID)
        let store = try XCTUnwrap(s.stores[id])
        s.host.activate(store, settings: s.settings) // normally done by EditorView
        s.host.textView.insertText("+mine", replacementRange: NSRange(location: 3, length: 0))
        XCTAssertEqual(store.logicalString(), "one+mine")
        XCTAssertTrue(store.undoManager.canUndo)
        try Data("two".utf8).write(to: f)
        await s.handleExternalChange(id)
        XCTAssertTrue(s.banner?.actions.contains(where: { $0.action == .saveAs }) == true)
        let conflict = try XCTUnwrap(s.session.buffers[id]?.externalChange)
        let generation = store.generation

        var prompts = 0
        let reload = try XCTUnwrap(s.applyConflictAction(.reloadFromDisk) { alert in
            prompts += 1
            XCTAssertEqual(alert.buttons.map(\.title), [String(localized: "Cancel"), String(localized: "Discard Changes")])
            XCTAssertEqual(alert.buttons[0].keyEquivalent, "\r")
            XCTAssertTrue(alert.buttons[1].hasDestructiveAction)
            return .alertFirstButtonReturn
        })
        await reload.value

        XCTAssertEqual(prompts, 1)
        XCTAssertEqual(store.logicalString(), "one+mine")
        XCTAssertEqual(store.generation, generation)
        XCTAssertTrue(s.isDirtyNow(id))
        XCTAssertEqual(s.session.buffers[id]?.conflict, .external)
        XCTAssertEqual(s.session.buffers[id]?.externalChange, conflict)
        XCTAssertTrue(s.banner?.actions.contains(where: { $0.action == .saveAs }) == true)
        let flushed = await s.performFlush()
        XCTAssertTrue(flushed)
        let restored = await launch()
        XCTAssertEqual(restored.stores[id]?.logicalString(), "one+mine")
        XCTAssertEqual(restored.session.buffers[id]?.conflict, .external)
        store.undoManager.undo()
        XCTAssertEqual(store.logicalString(), "one")
        XCTAssertEqual(try String(contentsOf: f, encoding: .utf8), "two")
    }

    func testConfirmReloadOfDirtyTabUsesDiskWithoutUndo() async throws {
        let f = files.appendingPathComponent("confirm-reload.txt")
        try Data("one".utf8).write(to: f)
        let s = await launch()
        await s.openURLsAsync([f])
        let id = try XCTUnwrap(s.session.selectedBufferID)
        let store = try XCTUnwrap(s.stores[id])
        s.host.activate(store, settings: s.settings) // normally done by EditorView
        s.host.textView.insertText("+mine", replacementRange: NSRange(location: 3, length: 0))
        XCTAssertEqual(store.logicalString(), "one+mine")
        try Data("two".utf8).write(to: f)
        await s.handleExternalChange(id)
        XCTAssertEqual(s.session.buffers[id]?.conflict, .external)

        var prompts = 0
        let reload = try XCTUnwrap(s.applyConflictAction(.reloadFromDisk) { alert in
            prompts += 1
            XCTAssertEqual(alert.informativeText, String(localized: "Your unsaved changes will be lost. This can’t be undone."))
            return .alertSecondButtonReturn
        })
        await reload.value

        XCTAssertEqual(prompts, 1)
        XCTAssertEqual(store.logicalString(), "two")
        XCTAssertFalse(store.undoManager.canUndo)
        XCTAssertFalse(s.isDirtyNow(id))
        XCTAssertEqual(s.session.buffers[id]?.conflict, ConflictState.none)
    }

    /// Typing while Reload From Disk reads the file cancels the reload: replacing then would drop the edit with no undo.
    func testEditDuringReloadIsKept() async throws {
        let f = files.appendingPathComponent("r.txt")
        try Data("one".utf8).write(to: f)
        let s = await launch()
        await s.openURLsAsync([f])
        let id = s.session.selectedBufferID!
        try Data("two".utf8).write(to: f)
        let reload = Task { await s.reloadFromDisk(id) }
        await Task.yield()                 // the reload is now reading off the main actor
        type("+mine", into: s)
        await reload.value
        XCTAssertEqual(s.stores[id]?.logicalString(), "one+mine")
        XCTAssertTrue(s.isDirtyNow(id))
    }

    /// A failed in-place save (disk full mid-write) puts the old bytes back instead of leaving a cut file.
    func testFailedInPlaceWriteRestoresOriginal() throws {
        let f = files.appendingPathComponent("full.txt")
        let original = Data("sixteen bytes!!\n".utf8)
        try original.write(to: f)
        var calls = 0
        XCTAssertThrowsError(try FileSaver.writeInPlace(Data("a much longer replacement text\n".utf8), at: f,
                                                        original: original) { fh, data in
            calls += 1
            if calls == 1 {
                try fh.write(contentsOf: data.prefix(1))
                throw CocoaError(.fileWriteOutOfSpace)
            }
            try fh.write(contentsOf: data)
        })
        XCTAssertEqual(try Data(contentsOf: f), original)
    }

    func testExternalChangeOnDirtyBufferNeverOverwritesEvenAcrossRelaunch() async throws {
        let f = files.appendingPathComponent("d.txt")
        try Data("base".utf8).write(to: f)
        let a = await launch()
        await a.openURLsAsync([f])
        let id = a.session.selectedBufferID!
        let ack = a.session.buffers[id]!.diskContentHash
        type("+mine", into: a)
        try Data("H2".utf8).write(to: f)                         // another program edits the file
        await a.handleExternalChange(id)
        XCTAssertEqual(a.session.buffers[id]?.conflict, .external)
        XCTAssertEqual(a.stores[id]?.logicalString(), "base+mine")  // text untouched
        XCTAssertEqual(a.session.buffers[id]?.diskContentHash, ack) // baseline not advanced
        await a.performFlush()

        // Quit and relaunch: the warning survives and the stored hash is still the old acknowledgement.
        let b = await launch()
        XCTAssertEqual(b.session.buffers[id]?.conflict, .external)
        XCTAssertEqual(b.session.buffers[id]?.diskContentHash, ack)
        XCTAssertEqual(b.stores[id]?.logicalString(), "base+mine")

        // Save without confirmation must refuse and leave H2 on disk (this is what Cancel relies on).
        let out = await b.performSave(id: id, url: f, overwrite: false, presenter: nil)
        XCTAssertEqual(out, .conflict)
        XCTAssertEqual(try String(contentsOf: f, encoding: .utf8), "H2")
        XCTAssertEqual(b.session.buffers[id]?.diskContentHash, ack)
    }

    func testCleanBufferWhoseFileChangedWhileClosedPromptsOnLaunch() async throws {
        let f = files.appendingPathComponent("e.txt")
        try Data("old".utf8).write(to: f)
        let a = await launch()
        await a.openURLsAsync([f])
        let id = a.session.selectedBufferID!
        await a.performFlush()
        try Data("new".utf8).write(to: f)
        let b = await launch()
        XCTAssertEqual(b.stores[id]?.logicalString(), "old")
        XCTAssertEqual(b.session.buffers[id]?.conflict, .external)
        XCTAssertNotNil(b.banner)
    }

    func testDeletedFileOnLaunchBecomesMissingAndKeepsText() async throws {
        let f = files.appendingPathComponent("gone.txt")
        try Data("keep".utf8).write(to: f)
        let a = await launch()
        await a.openURLsAsync([f])
        let id = a.session.selectedBufferID!
        type("!", into: a)
        await a.performFlush()
        try FileManager.default.removeItem(at: f)
        let b = await launch()
        XCTAssertEqual(b.session.buffers[id]?.conflict, .missing)
        XCTAssertEqual(b.stores[id]?.logicalString(), "keep!")
    }

    func testDiscardedTabDoesNotComeBack() async {
        let a = await launch()
        type("secret", into: a)
        let id = a.session.selectedBufferID!
        await a.performFlush()
        a.removeBuffer(id)                      // Discard
        try? await Task.sleep(for: .milliseconds(300))
        let snap = root.appendingPathComponent("Buffers/\(id.uuidString).snapshot")
        XCTAssertFalse(FileManager.default.fileExists(atPath: snap.path))
        let b = await launch()
        XCTAssertNil(b.session.buffers[id])
        XCTAssertFalse(b.stores.values.contains { $0.logicalString() == "secret" })
    }

    func testCorruptManifestStillRecoversSnapshots() async throws {
        let a = await launch()
        type("precious", into: a)
        let id = a.session.selectedBufferID!
        await a.performFlush()
        try Data("garbage".utf8).write(to: root.appendingPathComponent("Session/session.json"))
        let b = await launch()
        XCTAssertTrue(b.stores.values.contains { $0.logicalString() == "precious" })
        XCTAssertTrue(b.session.orderedBuffers.contains { $0.title.hasPrefix("Recovered") })
        _ = id
    }

    func testNothingWrittenBeforeGateOpens() async {
        let s = AppState(root: root, autoRestore: false)
        s.flushImmediately()
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("Session/session.json").path))
    }

    /// Save trims trailing whitespace and adds the final newline, in the buffer (one undo step) and on disk.
    func testSaveCleansUpTrailingWhitespaceAndFinalNewline() async throws {
        let url = files.appendingPathComponent("clean.swift")
        try "let a = 1\n".write(to: url, atomically: true, encoding: .utf8)
        let s = await launch()
        let previousSettings = s.settings
        defer { previousSettings.save() }
        var cleanupSettings = previousSettings
        cleanupSettings.trimTrailingWhitespaceOnSave = true
        cleanupSettings.ensureFinalNewline = true
        s.updateSettings(cleanupSettings)
        await s.openURLsAsync([url])
        s.host.activate(s.activeStore!, settings: s.settings)
        s.host.textView.insertText("let b = 2   \nlet c = 3", replacementRange: NSRange(location: 10, length: 0))
        closeEventUndoGroup(s)
        let saved = await s.saveFlow(s.session.selectedBufferID!)
        XCTAssertTrue(saved)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "let a = 1\nlet b = 2\nlet c = 3\n")
        XCTAssertEqual(s.activeStore?.logicalString(), "let a = 1\nlet b = 2\nlet c = 3\n")
        s.activeStore?.undoManager.undo()
        XCTAssertEqual(s.activeStore?.logicalString(), "let a = 1\nlet b = 2   \nlet c = 3")
    }

    /// Ends the undo group AppKit opened for this "event"; separate key presses would each get their own.
    private func closeEventUndoGroup(_ s: AppState) {
        guard let um = s.activeStore?.undoManager else { return }
        while um.groupingLevel > 0 { um.endUndoGrouping() }
    }

    func testSuccessfulFlushClearsAnEarlierQuitRefusal() async {
        let s = await launch()
        s.terminationRefused = true      // an earlier Quit timed out or failed
        type("x", into: s)
        await s.performFlush()
        XCTAssertFalse(s.terminationRefused)   // the next Quit flushes instead of offering a lossy exit
    }

    func testPastedCRLFSavesAsCRLFWithoutDoubledBreaks() async throws {
        let f = files.appendingPathComponent("win.txt")
        try Data("a\r\nb\r\n".utf8).write(to: f)
        let s = await launch()
        await s.openURLsAsync([f])
        let id = s.session.selectedBufferID!
        s.host.activate(s.stores[id]!, settings: s.settings)
        s.host.textView.setSelectedRange(NSRange(location: s.stores[id]!.length, length: 0))
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        pb.clearContents()
        pb.setString("c\r\nd\r\n", forType: .string)
        XCTAssertTrue(s.host.textView.readSelection(from: pb, type: .string))
        let outcome = await s.performSave(id: id, url: f, overwrite: false, presenter: s.monitors[id])
        XCTAssertEqual(outcome, .saved)
        XCTAssertEqual(try Data(contentsOf: f), Data("a\r\nb\r\nc\r\nd\r\n".utf8))
    }

    /// `n` snapshots with no manifest: the next launch adopts each one as a Recovered tab.
    private func writeOrphanSnapshots(_ n: Int) throws {
        let dir = root.appendingPathComponent("Buffers")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for i in 0..<n { try Data("tab \(i)".utf8).write(to: dir.appendingPathComponent("\(UUID().uuidString).snapshot")) }
    }

    /// Restore never drops a buffer to stay under the limit; the limit only stops new tabs.
    func testRestoreIsNotCappedByTheTabLimit() async throws {
        try writeOrphanSnapshots(EditorSession.maxTabs + 1)
        let s = await launch()
        XCTAssertEqual(s.session.tabOrder.count, EditorSession.maxTabs + 1)
        XCTAssertFalse(s.newTab())
        await s.performFlush()
    }

    /// Close Unmodified Tabs asks nothing, so it must never take a tab that holds anything unsaved,
    /// and no batch close takes a pinned tab.
    func testCloseUnmodifiedKeepsEverythingUnsaved() async throws {
        let clean = files.appendingPathComponent("clean.txt"), edited = files.appendingPathComponent("edited.txt")
        let pinned = files.appendingPathComponent("pinned.txt")
        for (f, text) in [(clean, "a"), (edited, "b"), (pinned, "c")] { try Data(text.utf8).write(to: f) }
        let s = await launch()
        await s.openURLsAsync([clean, edited, pinned])
        let editedID = try XCTUnwrap(s.bufferID(for: edited))
        let pinnedID = try XCTUnwrap(s.bufferID(for: pinned))
        s.setPinned(pinnedID, true)
        type(" changed", into: s, at: editedID)
        s.newTab()                                   // empty Untitled: goes
        s.newTab(); type("notes", into: s)           // Untitled with text: stays
        let notesID = s.session.selectedBufferID!

        s.closeTabs(.unmodified, around: editedID)
        XCTAssertEqual(s.session.tabOrder, [pinnedID, editedID, notesID])
        XCTAssertEqual(s.stores[editedID]?.logicalString(), "b changed")
        XCTAssertEqual(try String(contentsOf: edited, encoding: .utf8), "b")
    }

    /// Save All writes every edited file tab and leaves tabs without a file as they are.
    func testSaveAllWritesEditedFilesOnly() async throws {
        let one = files.appendingPathComponent("one.txt"), two = files.appendingPathComponent("two.txt")
        try Data("1\n".utf8).write(to: one)
        try Data("2\n".utf8).write(to: two)
        let s = await launch()
        await s.openURLsAsync([one, two])
        type("one\n", into: s, at: try XCTUnwrap(s.bufferID(for: one)))
        type("two\n", into: s, at: try XCTUnwrap(s.bufferID(for: two)))
        s.newTab(); type("draft", into: s)
        let draft = s.session.selectedBufferID!

        await s.saveAllAsync()
        XCTAssertEqual(try String(contentsOf: one, encoding: .utf8), "1\none\n")
        XCTAssertEqual(try String(contentsOf: two, encoding: .utf8), "2\ntwo\n")
        XCTAssertTrue(s.isDirtyNow(draft))
        XCTAssertEqual(s.session.orderedBuffers.filter { s.isDirtyNow($0.id) }.map(\.id), [draft])
    }

    /// Saving through a symlink keeps the target's mode (0600, not the symlink's 0755), and saving an empty
    /// buffer over an unreadable existing file refuses to report a false success.
    func testSymlinkSaveKeepsTargetModeAndUnreadableFileDoesNotFakeSave() async throws {
        let target = files.appendingPathComponent("secret.txt")
        let link = files.appendingPathComponent("secret-link.txt")
        try Data("old\n".utf8).write(to: target)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        let stats = try FileSaver.save(logicalLF: "new\n", to: link, encoding: .utf8, lineEnding: .lf,
                                       acknowledgedDiskHash: ContentHash.sha256Hex(Data("old\n".utf8)),
                                       overwriteConfirmed: false, presenter: nil)
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "new\n")
        XCTAssertNoThrow(try FileManager.default.destinationOfSymbolicLink(atPath: link.path))
        XCTAssertEqual(stats.posixPermissions & 0o777, 0o600)

        let locked = files.appendingPathComponent("writeonly.txt")
        try Data("keep\n".utf8).write(to: locked)
        try FileManager.default.setAttributes([.posixPermissions: 0o200], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: locked.path) }
        XCTAssertThrowsError(try FileSaver.save(logicalLF: "", to: locked, encoding: .utf8, lineEnding: .lf,
                                                acknowledgedDiskHash: ContentHash.sha256Hex(Data("keep\n".utf8)),
                                                overwriteConfirmed: false, presenter: nil))
    }

    /// Regression guards for text-corrupting/crashing line edits and cross-window recovery epochs.
    func testLineEditingBoundsBlockCommentAndRecoveryEpochGuard() async throws {
        let moved = try XCTUnwrap(LineEditing.moveDown(in: "abc\ndef" as NSString, selection: NSRange(location: 0, length: 4)))
        XCTAssertLessThanOrEqual(NSMaxRange(moved.selection), 7)

        let commented = LineEditing.toggleComment(in: "  " as NSString, selection: NSRange(location: 2, length: 0),
                                                  syntax: .block("/*", "*/"))
        XCTAssertEqual(commented.edits.count, 1)
        XCTAssertEqual(commented.edits[0].range, NSRange(location: 2, length: 0))
        XCTAssertEqual(commented.edits[0].string, "/*  */")

        let actor = RecoveryActor(root: root)
        await actor.setLaunchGateOpen(true)
        let id = UUID()
        let manifest = SessionFile()
        _ = await actor.flush(items: [FlushItem(id: id, generation: 10, logicalLF: "old", epoch: 0)], manifest: manifest, seq: 1)
        _ = await actor.remove(id: id, manifest: manifest, seq: 2)
        let epoch = await actor.readmit(id)
        // Stale pre-transfer flush with higher generation (10) from epoch 0 must be dropped.
        _ = await actor.flush(items: [FlushItem(id: id, generation: 10, logicalLF: "stale", epoch: 0)], manifest: manifest, seq: 3)
        let out = await actor.flush(items: [FlushItem(id: id, generation: 0, logicalLF: "fresh", epoch: epoch)], manifest: manifest, seq: 4)
        XCTAssertEqual(out.written[id], 0)
        XCTAssertEqual(try RecoveryStore(root: root).readSnapshot(recoveryFile: "\(id.uuidString).snapshot"), "fresh")
    }
}

/// Typing latency on the main thread: the keystroke path must stay O(1) on a large document.
@MainActor
final class TypingLatencyTests: XCTestCase {
    func testKeystrokePathIsCheapOnA3MBDocument() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("TL-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let s = AppState(root: root, autoRestore: false)
        await s.restore()
        let store = s.activeStore!
        let line = "let value = \"some text here\" // 0123456789\n"
        store.replaceLogicalText(String(repeating: line, count: 70_000), recordUndo: false, settings: s.settings)   // ~3 MB
        s.host.activate(store, settings: s.settings)
        s.setLanguage(.python)
        try await Task.sleep(for: .milliseconds(100))

        let n = 200
        let start = ContinuousClock.now
        for i in 0..<n {
            s.host.textView.insertText("x", replacementRange: NSRange(location: 1000 + i, length: 0))
        }
        let perKey = (ContinuousClock.now - start) / n
        print("per-keystroke main-thread cost on 3 MB doc: \(perKey)")
        XCTAssertLessThan(perKey, .milliseconds(8))
    }
}
