import SwiftUI
import XCTest
@testable import TinyEdit

final class MarkdownPreviewWidthTests: XCTestCase {
    func testWidthDefaultsToUnlimitedAndPersists() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var settings = EditorSettings.load(from: defaults)
        XCTAssertEqual(settings.markdownPreviewWidth, .unlimited)
        for width in MarkdownPreviewWidth.allCases.reversed() {
            settings.markdownPreviewWidth = width
            settings.save(to: defaults)
            XCTAssertEqual(EditorSettings.load(from: defaults).markdownPreviewWidth, width)
        }
    }

    @MainActor
    func testReadingColumnCentersAndShrinksToFit() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 300),
                              styleMask: .borderless, backing: .buffered, defer: false)
        let blocks: [MarkdownNode] = [.paragraph(AttributedString("A short paragraph"))]
        let host = NSHostingView(rootView: MarkdownPage(blocks: blocks))
        window.contentView = host

        func label(in view: NSView) -> MarkdownLabelView? {
            if let label = view as? MarkdownLabelView { return label }
            for child in view.subviews {
                if let match = label(in: child) { return match }
            }
            return nil
        }

        func checkColumn(limit: CGFloat = .infinity) throws {
            host.layoutSubtreeIfNeeded()
            let text = try XCTUnwrap(label(in: host))
            let clip = try XCTUnwrap(text.enclosingScrollView?.contentView)
            let frame = text.convert(text.bounds, to: clip)
            let available = clip.bounds.width - 2 * MarkdownStyle.pagePadding
            XCTAssertEqual(frame.width, min(limit, available), accuracy: 1)
            XCTAssertEqual(frame.midX, clip.bounds.midX, accuracy: 1)
        }

        try checkColumn()
        host.rootView = MarkdownPage(blocks: blocks, maxContentWidth: MarkdownPreviewWidth.regular.limit)
        try checkColumn(limit: 800)
        window.setContentSize(NSSize(width: 480, height: 300))
        try checkColumn(limit: 800)
    }
}
