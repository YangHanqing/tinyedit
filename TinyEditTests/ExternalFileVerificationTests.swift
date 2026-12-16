import AppKit
import XCTest
@testable import TinyEdit

/// Holds the read, not the main actor, so tests can exercise commands while restore is still checking disk.
private actor ParkedFileReads {
    private var blocked = true
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private(set) var calls: [String: Int] = [:]
    private(set) var peak = 0
    private var active = 0

    func read(_ url: URL) async -> String? {
        calls[url.lastPathComponent, default: 0] += 1
        active += 1
        peak = max(peak, active)
        defer { active -= 1 }
        if blocked { await withCheckedContinuation { waiters.append($0) } }
        return await ExternalFileHashReader.diskHash(url)
    }

    func release() {
        blocked = false
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
    }
}

@MainActor
final class ExternalFileVerificationTests: XCTestCase {
    func testRestoreAllowsCommandsWhileChecksAreParkedAndCoalescesRepeatedChecks() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("TinyEditChecks-\(UUID().uuidString)")
        let root = base.appendingPathComponent("root")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let urls = (1...4).map { base.appendingPathComponent("file-\($0).txt") }
        for url in urls { try Data("before".utf8).write(to: url) }
        let a = AppState(root: root, autoRestore: false)
        await a.restore()
        await a.openURLsAsync(urls)
        let editedID = try XCTUnwrap(a.bufferID(for: urls[3]))
        let store = try XCTUnwrap(a.stores[editedID])
        store.textStorage.replaceCharacters(in: NSRange(location: store.length, length: 0), with: "+draft")
        let flushed = await a.performFlush()
        XCTAssertTrue(flushed)
        await a.shutDown()

        for url in urls { try Data("outside".utf8).write(to: url) }
        let extra = base.appendingPathComponent("new-open.txt")
        try Data("new open".utf8).write(to: extra)
        let reads = ParkedFileReads()
        let b = AppState(root: root, autoRestore: false)
        b.readExternalFileHash = { url in await reads.read(url) }
        let restoring = Task { await b.restore() }

        for _ in 0..<250 {
            if await reads.peak >= ExternalFileHashReader.maxConcurrentReads { break }
            try? await Task.sleep(for: .milliseconds(20))
        }
        let parked = await reads.calls
        XCTAssertEqual(parked.values.reduce(0, +), ExternalFileHashReader.maxConcurrentReads)
        XCTAssertTrue(b.launchGateOpen, "commands must not wait on the disk reader")
        XCTAssertEqual(b.stores[editedID]?.logicalString(), "before+draft")
        let newTabCreated = b.newTab()
        XCTAssertTrue(newTabCreated)

        // Focus-like checks join the same pass; notification bursts share one trailing pass.
        var repeatedName: String?
        if let entry = b.fileURLs.first(where: { parked[$0.value.lastPathComponent] == 1 }) {
            repeatedName = entry.value.lastPathComponent
            let inFlight = b.externalFileChecks[entry.key]
            XCTAssertNotNil(inFlight)
            for _ in 0..<3 {
                XCTAssertEqual(b.scheduleExternalFileCheck(entry.key), inFlight)
                XCTAssertEqual(b.scheduleExternalFileCheck(entry.key, fromNotification: true), inFlight)
            }
        } else {
            XCTFail("No restored file check was parked")
        }

        b.openURLs([extra])
        for _ in 0..<250 where b.bufferID(for: extra) == nil { try? await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNotNil(b.bufferID(for: extra), "opening a file must not wait behind the restored checks")
        await reads.release()
        await restoring.value
        if let id = b.bufferID(for: extra) { await b.externalFileChecks[id]?.value }

        let peak = await reads.peak
        XCTAssertLessThanOrEqual(peak, ExternalFileHashReader.maxConcurrentReads)
        let calls = await reads.calls
        if let repeatedName { XCTAssertEqual(calls[repeatedName], 2) }
        for url in urls {
            let id = try XCTUnwrap(b.bufferID(for: url))
            XCTAssertEqual(b.session.buffers[id]?.conflict, .external)
        }
        XCTAssertEqual(b.stores[editedID]?.logicalString(), "before+draft")
        XCTAssertTrue(b.isDirtyNow(editedID))
        await b.shutDown()
    }

    func testStableFocusSkipsHashButNotificationAndSameSizeRewriteDoNot() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("TinyEditChecks-\(UUID().uuidString)")
        let root = base.appendingPathComponent("root")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let url = base.appendingPathComponent("same-size.txt")
        let mtime = Date(timeIntervalSince1970: 1_600_000_000)
        try Data("before".utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: url.path)

        let reads = ParkedFileReads()
        await reads.release()
        let state = AppState(root: root, autoRestore: false)
        state.readExternalFileHash = { url in await reads.read(url) }
        await state.restore()
        await state.openURLsAsync([url])
        let id = try XCTUnwrap(state.bufferID(for: url))
        await state.checkSelectedFileForExternalChanges()
        // Below we call focus checks explicitly: no presenter callback is needed to detect the rewrite.
        state.monitors[id]?.onChange = nil

        for _ in 0..<3 { await state.checkSelectedFileForExternalChanges() }
        let stableCalls = await reads.calls[url.lastPathComponent]
        XCTAssertEqual(stableCalls, 1, "only the initial verification should hash an unchanged file")
        XCTAssertNotNil(state.verifiedExternalFiles[id])

        await state.handleExternalChange(id)
        let notifiedCalls = await reads.calls[url.lastPathComponent]
        XCTAssertEqual(notifiedCalls, 2, "presenter notifications still verify the bytes")

        let fh = try FileHandle(forWritingTo: url)
        try fh.write(contentsOf: Data("rewrit".utf8))
        try fh.close()
        try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: url.path)
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual(attrs[.modificationDate] as? Date, mtime)
        XCTAssertEqual((attrs[.size] as? NSNumber)?.intValue, 6)

        await state.checkSelectedFileForExternalChanges()
        let rewriteCalls = await reads.calls[url.lastPathComponent]
        XCTAssertEqual(rewriteCalls, 3, "a same-size rewrite with the old mtime must still be checked")
        XCTAssertEqual(state.session.buffers[id]?.conflict, .external)
        XCTAssertEqual(state.stores[id]?.logicalString(), "before")
        await state.shutDown()
    }

}
