import os
import AppKit
import SwiftUI

/// User-selectable appearance. `.system` follows the macOS setting; the others pin `NSApp.appearance`,
/// which every window, menu and the text view inherit.
enum AppearanceMode: String, CaseIterable, Sendable {
    case system, light, dark

    var label: String {
        switch self {
        case .system: String(localized: "System")
        case .light: String(localized: "Light")
        case .dark: String(localized: "Dark")
        }
    }

    var nsAppearance: NSAppearance? {
        switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }

    @MainActor
    func apply() { NSApp.appearance = nsAppearance }
}

enum ThemeToken: Int, CaseIterable, Sendable {
    case editorBackground
    case backgroundPattern
    case chromeBackground
    case separator
    case tabSelectedBackground
    case tabHoverBackground
    case controlRaised
    case textSelection
    case warningBackground
    case textPrimary
    case textSecondary
    case textTertiary
    case gutterText
    case accent
    case onAccent
    case warning
    case error
    case success
    case whitespaceMarker
    case changeAdded
    case changeModified
    case changeDeleted
    case diffAddedBackground
    case diffAddedHighlight
    case diffRemovedBackground
    case diffRemovedHighlight
    case whitespaceMarkerFaint
    case currentLine
    case indentGuide
    case occurrenceHighlight
    case bracketMatch
    case bracketMatchBorder
    case findMatch
    case findMatchCurrent
    case syntaxKeyword
    case syntaxString
    case syntaxNumber
    case syntaxComment
    case syntaxLiteral
    case syntaxKey
    case syntaxEntity
    case syntaxAttribute
    case syntaxCode
    case syntaxPreprocessor
    case syntaxAdded
    case syntaxRemoved

    func hex(_ dark: Bool) -> UInt32 {
        switch self {
        case .editorBackground: dark ? 0x1E1F22 : 0xFFFFFF
        case .backgroundPattern: dark ? 0x3E4A54 : 0xCADCE2
        case .chromeBackground: dark ? 0x2A2B2F : 0xF3F3F5
        case .separator: dark ? 0x3A3B40 : 0xDEDEE3
        case .tabSelectedBackground: dark ? 0x37425E : 0xDCE5FC
        case .tabHoverBackground: dark ? 0x34353A : 0xE7E7EB
        case .controlRaised: dark ? 0x4A4B52 : 0xFFFFFF
        case .textSelection: dark ? 0x3B4F78 : 0xC9DBFB
        case .warningBackground: dark ? 0x3B3220 : 0xFFF3D1
        case .textPrimary: dark ? 0xE4E4E7 : 0x1D1D1F
        case .textSecondary: dark ? 0xA4A5AD : 0x5E5F66
        case .textTertiary: dark ? 0x7C7D85 : 0x84858C
        case .gutterText: dark ? 0x6C6D75 : 0x8A8B92
        case .accent: dark ? 0x7AA2FF : 0x2F6BED
        case .onAccent: dark ? 0x14161B : 0xFFFFFF
        case .warning: dark ? 0xF2C14E : 0x8A5B00
        case .error: dark ? 0xFF6B6B : 0xC9302C
        case .success: dark ? 0x3FB950 : 0x1A7F37
        case .whitespaceMarker: dark ? 0xA9BBE0 : 0x5873A3
        case .changeAdded: dark ? 0x3FB950 : 0x2DA44E
        case .changeModified: dark ? 0x7AA2FF : 0x2F6BED
        case .changeDeleted: dark ? 0xF85149 : 0xCF222E
        case .diffAddedBackground: dark ? 0x1F3326 : 0xE7F6EA
        case .diffAddedHighlight: dark ? 0x2F5C3B : 0xB4E5BF
        case .diffRemovedBackground: dark ? 0x3A2427 : 0xFCEBEC
        case .diffRemovedHighlight: dark ? 0x6B3037 : 0xF5BEC2
        case .whitespaceMarkerFaint: dark ? 0x4A4C54 : 0xC2C4CA
        case .currentLine: dark ? 0x26282D : 0xF2F5FA
        case .indentGuide: dark ? 0x34363C : 0xE4E5EA
        case .occurrenceHighlight: dark ? 0x3A3D46 : 0xE1E6EF
        case .bracketMatch: dark ? 0x343B4C : 0xDCE6F8
        case .bracketMatchBorder: dark ? 0x5F6E90 : 0x9AB2DE
        case .findMatch: dark ? 0x433A24 : 0xFBEBA8
        case .findMatchCurrent: dark ? 0x60490D : 0xF6C343
        case .syntaxKeyword: dark ? 0xFF7AB2 : 0x9B2393
        case .syntaxString: dark ? 0xFC6A5D : 0xC41A16
        case .syntaxNumber: dark ? 0xD9C97C : 0x1C00CF
        case .syntaxComment: dark ? 0x8A949E : 0x6E7781
        case .syntaxLiteral: dark ? 0x67B7E4 : 0x0F68A0
        case .syntaxKey: dark ? 0x6BD1C6 : 0x326D74
        case .syntaxEntity: dark ? 0x7AA2F7 : 0x2349B3
        case .syntaxAttribute: dark ? 0xE5B567 : 0x8A5A00
        case .syntaxCode: dark ? 0xE0A872 : 0x9A4F1F
        case .syntaxPreprocessor: dark ? 0xFD8F3F : 0x7A3E9D
        case .syntaxAdded: dark ? 0x6BCB77 : 0x1A7F37
        case .syntaxRemoved: dark ? 0xFF7B72 : 0xCF222E
        }
    }
}

private struct ThemePair: Sendable {
    let light, dark: ResolvedPalette

    init(_ preferences: PalettePreferences) {
        light = ResolvedPalette(preferences.light, level: preferences[preferences.light])
        dark = ResolvedPalette(preferences.dark, level: preferences[preferences.dark])
    }

    func color(_ token: ThemeToken, in appearance: NSAppearance) -> NSColor {
        (appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light)[token]
    }
}

/// AppKit keeps dynamic colors inside text storage. SwiftUI needs a new Color identity
/// on palette changes even when the system appearance stays the same.
enum Theme {
    private static let pair = OSAllocatedUnfairLock(initialState: ThemePair(PalettePreferences()))

    @MainActor @Observable fileprivate final class Swatches {
        var colors = makeColors(ThemePair(PalettePreferences()))

        static func makeColors(_ pair: ThemePair) -> [Color] {
            ThemeToken.allCases.map { token in
                Color(nsColor: NSColor(name: nil) { pair.color(token, in: $0) })
            }
        }
    }

    @MainActor private static let swatches = Swatches()

    static let paletteChanged = Notification.Name("TinyEdit.paletteChanged")

    @MainActor static func apply(_ preferences: PalettePreferences) {
        let next = ThemePair(preferences)
        pair.withLock { $0 = next }
        swatches.colors = Swatches.makeColors(next)
        NotificationCenter.default.post(name: paletteChanged, object: nil)
    }

    @MainActor static func color(_ token: ThemeToken) -> Color {
        swatches.colors[token.rawValue]
    }

    private static func dynamic(_ token: ThemeToken) -> NSColor {
        NSColor(name: NSColor.Name("TinyEdit." + String(describing: token))) { appearance in
            pair.withLock { $0 }.color(token, in: appearance)
        }
    }

    // MARK: Surfaces
    static let editorBackground = dynamic(.editorBackground)
    static let backgroundPattern = dynamic(.backgroundPattern)
    /// Title row, tab bar, find bar, status bar.
    static let chromeBackground = dynamic(.chromeBackground)
    static let separator = dynamic(.separator)
    static let tabSelectedBackground = dynamic(.tabSelectedBackground)
    static let tabHoverBackground = dynamic(.tabHoverBackground)
    /// The selected segment of a segmented control, raised above `tabHoverBackground`.
    static let controlRaised = dynamic(.controlRaised)
    static let textSelection = dynamic(.textSelection)
    static let warningBackground = dynamic(.warningBackground)

    // MARK: Foregrounds
    static let textPrimary = dynamic(.textPrimary)
    static let textSecondary = dynamic(.textSecondary)
    static let textTertiary = dynamic(.textTertiary)
    static let gutterText = dynamic(.gutterText)
    static let accent = dynamic(.accent)
    /// Text and icons on an `accent` fill.
    static let onAccent = dynamic(.onAccent)
    static let warning = dynamic(.warning)
    static let error = dynamic(.error)
    static let success = dynamic(.success)
    /// Space and tab marks drawn over `textSelection`.
    static let whitespaceMarker = dynamic(.whitespaceMarker)

    // MARK: Gutter marks for lines changed by a disk reload
    static let changeAdded = dynamic(.changeAdded)
    static let changeModified = dynamic(.changeModified)
    static let changeDeleted = dynamic(.changeDeleted)

    // MARK: Compare With (unified diff rows, and the changed part of a paired line)
    static let diffAddedBackground = dynamic(.diffAddedBackground)
    static let diffAddedHighlight = dynamic(.diffAddedHighlight)
    static let diffRemovedBackground = dynamic(.diffRemovedBackground)
    static let diffRemovedHighlight = dynamic(.diffRemovedHighlight)

    /// Blanks outside the selection while Show Invisible Characters is on.
    static let whitespaceMarkerFaint = dynamic(.whitespaceMarkerFaint)

    // MARK: Editor decorations, painted beneath the text
    static let currentLine = dynamic(.currentLine)
    static let indentGuide = dynamic(.indentGuide)
    /// Other occurrences of the selected text.
    static let occurrenceHighlight = dynamic(.occurrenceHighlight)
    static let bracketMatch = dynamic(.bracketMatch)
    static let bracketMatchBorder = dynamic(.bracketMatchBorder)

    // MARK: Find matches, drawn behind the text
    static let findMatch = dynamic(.findMatch)
    /// The match the selection is on; the selection color would read as inactive while the find field has focus.
    static let findMatchCurrent = dynamic(.findMatchCurrent)

    // MARK: Syntax (all at least 4.5:1 against `editorBackground` in both modes)
    static let syntaxKeyword = dynamic(.syntaxKeyword)
    static let syntaxString = dynamic(.syntaxString)
    static let syntaxNumber = dynamic(.syntaxNumber)
    static let syntaxComment = dynamic(.syntaxComment)
    static let syntaxLiteral = dynamic(.syntaxLiteral)
    static let syntaxKey = dynamic(.syntaxKey)
    static let syntaxEntity = dynamic(.syntaxEntity)
    static let syntaxAttribute = dynamic(.syntaxAttribute)
    static let syntaxCode = dynamic(.syntaxCode)
    static let syntaxPreprocessor = dynamic(.syntaxPreprocessor)
    static let syntaxAdded = dynamic(.syntaxAdded)
    static let syntaxRemoved = dynamic(.syntaxRemoved)

}

extension TokenKind {
    var color: NSColor {
        switch self {
        case .keyword, .taskBox: Theme.syntaxKeyword
        case .heading, .tag: Theme.syntaxEntity
        case .string: Theme.syntaxString
        case .number: Theme.syntaxNumber
        case .comment, .taskDone: Theme.syntaxComment
        case .boolean, .null: Theme.syntaxLiteral
        case .code: Theme.syntaxCode
        case .key: Theme.syntaxKey
        case .attribute: Theme.syntaxAttribute
        case .preprocessor: Theme.syntaxPreprocessor
        case .added: Theme.syntaxAdded
        case .removed: Theme.syntaxRemoved
        }
    }
}

/// SwiftUI mirrors of the chrome tokens.
extension Color {
    @MainActor static var editorBackground: Color { Theme.color(.editorBackground) }
    @MainActor static var chromeBackground: Color { Theme.color(.chromeBackground) }
    @MainActor static var separator: Color { Theme.color(.separator) }
    @MainActor static var tabSelectedBackground: Color { Theme.color(.tabSelectedBackground) }
    @MainActor static var tabHoverBackground: Color { Theme.color(.tabHoverBackground) }
    @MainActor static var controlRaised: Color { Theme.color(.controlRaised) }
    @MainActor static var warningBackground: Color { Theme.color(.warningBackground) }
    @MainActor static var textPrimary: Color { Theme.color(.textPrimary) }
    @MainActor static var textSecondary: Color { Theme.color(.textSecondary) }
    @MainActor static var textTertiary: Color { Theme.color(.textTertiary) }
    @MainActor static var accent: Color { Theme.color(.accent) }
    @MainActor static var onAccent: Color { Theme.color(.onAccent) }
    @MainActor static var warning: Color { Theme.color(.warning) }
    @MainActor static var error: Color { Theme.color(.error) }
    @MainActor static var success: Color { Theme.color(.success) }
    @MainActor static var changeAdded: Color { Theme.color(.changeAdded) }
    @MainActor static var changeDeleted: Color { Theme.color(.changeDeleted) }
}

/// 1 pt hairline in the `separator` token; replaces `Divider()` in the window chrome.
struct ThemeDivider: View {
    var body: some View {
        Rectangle().fill(Color.separator).frame(height: 1)
    }
}
