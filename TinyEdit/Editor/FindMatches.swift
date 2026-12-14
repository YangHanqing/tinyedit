import AppKit

/// Searches the active buffer and supplies matches to the editor's visible decoration pass.
@MainActor
final class FindMatchController {
    private weak var host: EditorTextHost?
    private var task: Task<Void, Never>?
    private var matches: [NSRange] = []
    private var current: Int?
    private var capped = false
    private weak var matchedStore: BufferTextStore?
    private var matchedGeneration: UInt64?
    /// Called with (count, 1-based current, capped) after each search and selection move; nil count means no search.
    var onCountsChanged: ((Int?, Int?, Bool) -> Void)?

    init(host: EditorTextHost) { self.host = host }

    /// Searches `store` off the main thread after `delay`. With `selectFrom`, the first match at or after
    /// that offset is selected and scrolled to (typing in the find field).
    func schedule(store: BufferTextStore, query: String, caseSensitive: Bool, regex: Bool = false, delay: Duration,
                  selectFrom: Int? = nil) {
        guard !query.isEmpty else {
            clear()
            onCountsChanged?(nil, nil, false)
            return
        }
        task?.cancel()
        if matchedStore !== store || matchedGeneration != store.generation { host?.textView.setNeedsOverlays() }
        task = Task { [weak self] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled else { return }
            let generation = store.generation
            let text = store.logicalString()
            let work = Task.detached(priority: .userInitiated) {
                FindMatches.ranges(of: query, in: text as NSString, caseSensitive: caseSensitive, regex: regex,
                                   isCancelled: { Task.isCancelled })
            }
            let (ranges, capped) = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard let self, !Task.isCancelled, store.generation == generation,
                  let host = self.host, host.activeStore === store else { return }
            if let selectFrom, let i = FindMatches.firstIndex(atOrAfter: selectFrom, in: ranges) {
                host.textView.setSelectedRange(ranges[i])   // the selection-change callback runs before current is set
                host.textView.scrollRangeToVisible(ranges[i])
            }
            self.matches = ranges
            self.capped = capped
            self.matchedStore = store
            self.matchedGeneration = generation
            self.current = FindMatches.index(of: host.textView.selectedRange(), in: ranges)
            host.textView.findHighlights = ranges.isEmpty ? nil : { [weak self] range in
                self?.highlights(in: range) ?? ([], nil)
            }
            host.textView.setNeedsOverlays()
            self.report()
        }
    }

    func selectionChanged(_ store: BufferTextStore) {
        guard let host, matchedStore === store, matchedGeneration == store.generation, !matches.isEmpty else { return }
        let new = FindMatches.index(of: host.textView.selectedRange(), in: matches)
        guard new != current else { return }
        current = new
        host.textView.setNeedsOverlays()
        report()
    }

    /// Keep full-document counts, but only measure matches that reach the visible lines.
    private func highlights(in visible: NSRange) -> (ranges: ArraySlice<NSRange>, current: Int?) {
        guard let store = host?.activeStore, matchedStore === store,
              matchedGeneration == store.generation else { return ([], nil) }
        let first = matches.partitioningIndex { NSMaxRange($0) > visible.location }
        let end = matches.partitioningIndex { $0.location >= NSMaxRange(visible) }
        return (matches[first..<end], current)
    }

    func clear() {
        task?.cancel()
        matches = []
        current = nil
        capped = false
        matchedStore = nil
        matchedGeneration = nil
        host?.textView.findHighlights = nil
        host?.textView.setNeedsOverlays()
    }

    private func report() {
        onCountsChanged?(matches.count, current.map { $0 + 1 }, capped)
    }
}
