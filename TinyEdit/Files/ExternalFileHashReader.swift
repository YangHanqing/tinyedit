import Foundation
import Darwin

/// A quick hint for repeat focus checks, not a substitute for the coordinated write-time check.
struct ExternalFileFingerprint: Equatable, Sendable {
    private var device: dev_t
    private var inode: ino_t
    private var size: off_t
    private var modifiedSeconds: Int
    private var modifiedNanos: Int
    private var changedSeconds: Int
    private var changedNanos: Int

    static func read(_ url: URL) -> Self? {
        var info = stat()
        guard stat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        return Self(device: info.st_dev, inode: info.st_ino, size: info.st_size,
                    modifiedSeconds: info.st_mtimespec.tv_sec, modifiedNanos: info.st_mtimespec.tv_nsec,
                    changedSeconds: info.st_ctimespec.tv_sec, changedNanos: info.st_ctimespec.tv_nsec)
    }
}

struct ExternalFileHashReading: Sendable {
    var hash: String?
    /// Present only when the hash was successfully read and the file stayed stable across the read.
    var fingerprint: ExternalFileFingerprint?
}

/// Cap speculative whole-file reads across all windows, including simultaneous window restoration.
/// Saves do their own coordinated verification and never wait in this queue.
actor ExternalFileHashReader {
    static let shared = ExternalFileHashReader()
    static let maxConcurrentReads = 2

    private var active = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func read(_ url: URL, reusing previous: ExternalFileHashReading?,
              using loader: @Sendable (URL) async -> String?,
              isCurrent: @MainActor @Sendable () -> Bool) async -> ExternalFileHashReading? {
        if active < Self.maxConcurrentReads {
            active += 1
        } else {
            await withCheckedContinuation { waiting.append($0) }
        }
        defer {
            if waiting.isEmpty { active -= 1 }
            else { waiting.removeFirst().resume() }
        }
        // A closed or rebound tab might have been waiting behind two other files. Don't read it now.
        guard await isCurrent() else { return nil }
        let before = await fingerprint(at: url)
        if let previous, let known = previous.fingerprint, known == before { return previous }
        guard await isCurrent() else { return nil }
        let hash = await loader(url)
        guard let hash, !hash.hasPrefix("oversize:"), let before else {
            return ExternalFileHashReading(hash: hash, fingerprint: nil)
        }
        let after = await fingerprint(at: url)
        return ExternalFileHashReading(hash: hash, fingerprint: before == after ? before : nil)
    }

    private func fingerprint(at url: URL) async -> ExternalFileFingerprint? {
        await Task.detached(priority: .utility) { ExternalFileFingerprint.read(url) }.value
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
