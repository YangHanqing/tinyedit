import AppKit

struct VerifiedExternalFile {
    var url: URL
    var store: ObjectIdentifier
    var monitor: ObjectIdentifier
    var acknowledgedHash: String?
    var reading: ExternalFileHashReading
}

extension AppState {
    /// Replace the buffer with the disk version and acknowledge it. Used by
    /// Reload From Disk / Use Disk Version and Reopen with Encoding.
    /// The replacement is synchronous; afterwards the lines that differ from the replaced text are diffed
    /// off the main thread and marked in the gutter. Returns those changes, or nil when the text was too
    /// large to compare or was edited before the diff finished. Reopen with Encoding passes `markChanges: false`:
    /// the same bytes read another way are not changed lines.
    @discardableResult
    func applyDiskVersion(_ loaded: LoadedFile, to id: UUID, markChanges: Bool = true) async -> LineChanges? {
        guard let store = stores[id], var b = session.buffers[id] else { return nil }
        let old = store.logicalString()
        store.replaceLogicalText(loaded.logicalLF, recordUndo: false, settings: settings)
        b.encoding = loaded.encoding
        b.lineEnding = loaded.lineEnding
        b.lastSavedContentHash = loaded.logicalHash
        b.diskContentHash = loaded.rawHash
        b.diskFileSize = loaded.byteSize
        b.diskModificationDate = loaded.modificationDate
        b.conflict = .none
        b.dirty = false
        b.pasteSuggestion = nil
        pasteTasks[id]?.cancel()
        pasteTasks[id] = nil
        pasteTokens[id, default: 0] &+= 1
        b.cursorLocation = 0
        b.selectionLength = 0
        b.scrollPosition = 0
        session.buffers[id] = b
        store.viewState = .init()
        if id == session.selectedBufferID {
            host.textView.clearInlineHint()
            host.textView.setSelectedRange(NSRange(location: 0, length: 0))
            host.textView.scrollToBeginningOfDocument(nil)
            highlight.schedule(store: store, language: b.language, delay: .zero)
            schedulePreview(delay: .zero)
            refreshFindMatches(delay: .zero)
            refreshTaskCounts(id)
            refreshStatus()
        }
        flushImmediately()
        guard markChanges else {
            if host.activeStore === store { host.ruler?.needsDisplay = true }
            return nil
        }

        let gen = store.generation
        let new = loaded.logicalLF
        let changes = await Task.detached(priority: .utility) { LineDiff.changes(from: old, to: new) }.value
        guard let changes, stores[id] === store, store.generation == gen else { return nil }
        store.changeMarkers = changes.markers
        if host.activeStore === store { host.ruler?.needsDisplay = true }
        return changes
    }

    func reloadedToast(_ title: String, _ changes: LineChanges?) -> String {
        String(localized: "Reloaded: \(title)") + (changes?.summary.map { " (\($0))" } ?? "")
    }

    /// A presenter notification can report a write that happened after an in-flight read began.
    func handleExternalChange(_ id: UUID) async {
        if largeFiles[id] != nil { return scheduleLargeFileDiskCheck(id) }
        await scheduleExternalFileCheck(id, fromNotification: true)?.value
    }

    /// Focus, tab selection and restore share the read already queued for this tab. If the presenter
    /// reports a write during a read, do one trailing pass for all notifications received so far.
    func scheduleExternalFileCheck(_ id: UUID, fromNotification: Bool = false,
                                   forceHash: Bool = false) -> Task<Void, Never>? {
        guard !closing, stores[id] != nil, fileURLs[id] != nil else { return nil }
        if let check = externalFileChecks[id] {
            if fromNotification { externalFileChecksToRepeat.insert(id) }
            return check
        }
        let check = Task { [weak self] in
            guard let self else { return }
            defer { self.externalFileChecks[id] = nil }
            var force = fromNotification || forceHash
            repeat {
                self.externalFileChecksToRepeat.remove(id)
                await self.verifyFileOnDisk(id, forceHash: force)
                force = true // a trailing pass was requested by a presenter notification
            } while self.externalFileChecksToRepeat.contains(id)
        }
        externalFileChecks[id] = check
        return check
    }

    private func verifyFileOnDisk(_ id: UUID, forceHash: Bool) async {
        var waits = 0
        while !closing, savingIDs.contains(id), waits < 30 {
            try? await Task.sleep(for: .milliseconds(100))
            waits += 1
        }
        guard !closing, !savingIDs.contains(id), let url = fileURLs[id], let store = stores[id],
              let buffer = session.buffers[id] else { return }
        let monitor = monitors[id]
        let acknowledgedHash = buffer.diskContentHash
        let previous: ExternalFileHashReading?
        if !forceHash, let monitor, let cached = verifiedExternalFiles[id], cached.url == url,
           cached.store == ObjectIdentifier(store), cached.monitor == ObjectIdentifier(monitor),
           cached.acknowledgedHash == acknowledgedHash {
            previous = cached.reading
        } else {
            previous = nil
        }

        // Recheck after asynchronous queueing and before applying; a close, save, reload, relocation,
        // or newer disk notification can make the queued/read result obsolete.
        let isCurrent: @MainActor @Sendable () -> Bool = { [weak self] in
            guard let self, !self.closing, !self.savingIDs.contains(id), !self.externalFileChecksToRepeat.contains(id),
                  self.fileURLs[id] == url, self.stores[id] === store, self.monitors[id] === monitor,
                  let current = self.session.buffers[id], current.diskContentHash == acknowledgedHash,
                  current.conflict == buffer.conflict else { return false }
            return true
        }
        guard let reading = await ExternalFileHashReader.shared.read(url, reusing: previous, using: readExternalFileHash,
                                                                    isCurrent: isCurrent),
              isCurrent(), let current = session.buffers[id] else { return }
        if let monitor, reading.fingerprint != nil {
            verifiedExternalFiles[id] = VerifiedExternalFile(url: url, store: ObjectIdentifier(store),
                                                             monitor: ObjectIdentifier(monitor), acknowledgedHash: acknowledgedHash,
                                                             reading: reading)
        } else {
            verifiedExternalFiles[id] = nil
        }
        guard let diskHash = reading.hash else {
            if !FileManager.default.fileExists(atPath: url.path), current.conflict != .missing {
                session.buffers[id]?.conflict = .missing
                flushImmediately()
            }
            return
        }
        if diskHash == acknowledgedHash {
            if current.conflict == .missing {
                session.buffers[id]?.conflict = .none
                flushImmediately()
            }
            return // our own write, or no real change
        }
        // Keep the text, selection, undo history and acknowledged disk hash until the user chooses.
        // Bytes other than the ones a Keep My Version was about bring the banner back.
        switch current.externalChange {
        case let change? where change.hash == diskHash:
            break
        case let change? where change.hash == nil && change.kept:
            session.buffers[id]?.externalChange?.hash = diskHash
        default:
            session.buffers[id]?.externalChange = ExternalChange(hash: diskHash)
        }
        if current.conflict != .external {
            session.buffers[id]?.conflict = .external
            Log.files.info("conflict ->external")
            flushImmediately()
        }
    }

    /// Recheck on focus as well as presenter notifications: other programs may replace the file
    /// without coordinated writes. Reading and hashing happen off the main thread.
    func checkSelectedFileForExternalChanges() async {
        guard launchGateOpen, let id = session.selectedBufferID else { return }
        if largeFiles[id] != nil { return scheduleLargeFileDiskCheck(id) }
        await scheduleExternalFileCheck(id)?.value
    }

    func handleDeleted(_ id: UUID) async {
        if largeFiles[id] != nil { return scheduleLargeFileDiskCheck(id) }
        // Atomic-replace saves from other tools look like delete+create. Give the new file a moment.
        try? await Task.sleep(for: .milliseconds(300))
        guard let url = fileURLs[id], session.buffers[id] != nil else { return }
        if FileManager.default.fileExists(atPath: url.path) {
            await handleExternalChange(id)
        } else {
            session.buffers[id]?.conflict = .missing
            Log.files.info("conflict ->missing")
            flushImmediately()
        }
    }

    func handleMoved(_ id: UUID, to newURL: URL) {
        guard session.buffers[id] != nil else { return }
        // Moving an open file to Trash is a deletion from the user's perspective; never rebind saves into Trash.
        if newURL.pathComponents.contains(".Trash") || newURL.pathComponents.contains(".Trashes") {
            if session.buffers[id]?.conflict != .missing {
                session.buffers[id]?.conflict = .missing
                Log.files.info("conflict ->missing (trashed)")
                flushImmediately()
            }
            return
        }
        let old = fileURLs[id]
        let newStarted = access.start(newURL)
        if let bm = try? access.bookmark(for: newURL) { session.buffers[id]?.fileBookmark = bm }
        session.buffers[id]?.rememberFileURL(newURL)
        session.buffers[id]?.title = newURL.lastPathComponent
        fileURLs[id] = newURL
        monitors[id]?.update(url: newURL)
        // Only release the old scope if a new security scope was acquired (presenter-delivered URLs lack one).
        if let old, newStarted { access.stop(old) }
        flushImmediately()
    }

    @discardableResult
    func applyConflictAction(_ action: ConflictAction,
                             presentReloadConfirmation: (@MainActor (NSAlert) -> NSApplication.ModalResponse)? = nil) -> Task<Void, Never>? {
        guard let id = session.selectedBufferID else { return nil }
        switch action {
        case .reloadFromDisk:
            return Task { await reloadFromDisk(id, presentConfirmation: presentReloadConfirmation) }
        case .keepMyVersion:
            // The conflict stays, so the tab keeps its warning glyph; only the banner hides.
            let hash = session.buffers[id]?.externalChange?.hash
            session.buffers[id]?.externalChange = ExternalChange(hash: hash, kept: true)
        case .saveAs:
            return Task { _ = await saveAsFlow(id) }
        case .relocate:
            relocate(id)
        case .copyEdits:
            copyLargeFileEdits(id)
        }
        return nil
    }

    func reloadFromDisk(_ id: UUID,
                        presentConfirmation: (@MainActor (NSAlert) -> NSApplication.ModalResponse)? = nil) async {
        if largeFiles[id] != nil { return await reloadLargeFile(id) }
        guard let url = fileURLs[id], let encoding = session.buffers[id]?.encoding, let store = stores[id] else { return }
        let gen = store.generation
        if isDirtyNow(id) {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = String(localized: "Reload From Disk")
            alert.informativeText = String(localized: "Your unsaved changes will be lost. This can’t be undone.")
            alert.addButton(withTitle: String(localized: "Cancel"))
            alert.addButton(withTitle: String(localized: "Discard Changes"))
            alert.buttons[0].keyEquivalent = "\r"
            alert.buttons[0].keyEquivalentModifierMask = []
            alert.buttons[1].keyEquivalent = ""
            alert.buttons[1].hasDestructiveAction = true
            guard (presentConfirmation?(alert) ?? alert.runModal()) == .alertSecondButtonReturn,
                  fileURLs[id] == url,
                  textUnchanged(id, store: store, since: gen) else { return }
        }
        let result = await Task.detached(priority: .userInitiated) {
            Result { try FileLoader.load(from: url, decoding: .prefer(encoding)) }
        }.value
        let loaded: LoadedFile
        switch result {
        case .success(let file): loaded = file
        case .failure(FileOpenError.fileTooLarge(let bytes)):
            return showToast(Self.tooLargeMessage(url.lastPathComponent, bytes: bytes), error: true)
        case .failure:
            return showToast(String(localized: "Could not open file"), error: true)
        }
        guard fileURLs[id] == url, textUnchanged(id, store: store, since: gen) else { return }
        await applyDiskVersion(loaded, to: id)
    }

    /// A reload replaces the text without undo, so it applies only to the text the user agreed to replace:
    /// an edit made while the file was being read cancels it. Checked right before `applyDiskVersion`,
    /// whose replacement happens before its first `await`.
    func textUnchanged(_ id: UUID, store: BufferTextStore, since gen: UInt64) -> Bool {
        guard session.buffers[id] != nil, stores[id] === store else { return false }
        if store.generation == gen { return true }
        showToast(String(localized: "Not reloaded: the tab was edited while the file was being read"), error: true)
        return false
    }

    /// In-session rebind for a live buffer whose bookmark failed. Never replaces the text.
    func relocate(_ id: UUID) {
        guard let b = session.buffers[id] else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.message = String(localized: "Locate “\(b.displayTitle)”")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        unregisterFile(id)
        let started = access.start(url)
        guard let bm = try? access.bookmark(for: url) else {
            if started { access.stop(url) }
            showToast(String(localized: "Bookmark failed"), error: true)
            return
        }
        session.buffers[id]?.fileBookmark = bm
        session.buffers[id]?.rememberFileURL(url)
        registerFile(id: id, url: url)
        bookmarkBroken.remove(id)
        if let doc = largeFiles[id] {
            // Read where it is now; restored edits are checked against it before they apply.
            doc.ensureOpen(url)
            flushImmediately()
            return refreshLargeStatus()
        }
        Task {
            let loaded = await Task.detached { try? FileLoader.load(from: url) }.value
            // Compare with the acknowledged hash without clearing a stored external conflict.
            if let loaded, loaded.rawHash != self.session.buffers[id]?.diskContentHash {
                self.session.buffers[id]?.conflict = .external
            }
            self.flushImmediately()
        }
    }
}
