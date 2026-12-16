import Foundation

/// Cap speculative whole-file reads across all windows, including simultaneous window restoration.
/// Saves do their own coordinated verification and never wait in this queue.
actor ExternalFileHashReader {
    static let shared = ExternalFileHashReader()
    static let maxConcurrentReads = 2

    private var active = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func read(_ url: URL, using loader: @Sendable (URL) async -> String?) async -> String? {
        if active < Self.maxConcurrentReads {
            active += 1
        } else {
            await withCheckedContinuation { waiting.append($0) }
        }
        defer {
            if waiting.isEmpty { active -= 1 }
            else { waiting.removeFirst().resume() }
        }
        return await loader(url)
    }

    /// Hash the raw bytes, including files that were replaced with binary or non-UTF-8 data.
    static let diskHash: @Sendable (URL) async -> String? = { url in
        await Task.detached(priority: .utility) { () -> String? in
            do { return try FileLoader.rawHash(of: url) }
            catch FileOpenError.fileTooLarge(let bytes) {
                let date = FileLoader.regularFileStats(at: url)?.modificationDate
                return "oversize:\(bytes):\(date?.timeIntervalSinceReferenceDate ?? 0)"
            } catch { return nil }
        }.value
    }
}
