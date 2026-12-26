import AppKit
import os

enum Palette: String, CaseIterable, Sendable, Codable {
    case white, mist, paper, graphite, slate, sandstone

    var title: String {
        switch self {
        case .white: String(localized: "White")
        case .mist: String(localized: "Mist")
        case .paper: String(localized: "Paper")
        case .graphite: String(localized: "Graphite")
        case .slate: String(localized: "Slate")
        case .sandstone: String(localized: "Sandstone")
        }
    }

    var dark: Bool {
        switch self {
        case .graphite, .slate, .sandstone: true
        default: false
        }
    }

    // Each slider has a designed range. White already sits at maximum lightness.
    var range: ClosedRange<Int> { self == .white ? -40...0 : -20...20 }

    var colors: (low: UInt32, base: UInt32, high: UInt32, chrome: UInt32, text: UInt32) {
        switch self {
        case .white:     (0xD7D7D9, 0xFFFFFF, 0xFFFFFF, 0xF3F3F5, 0x1D1D1F)
        case .mist:      (0xD0DAE5, 0xF0F4F8, 0xFAFCFF, 0xE5EBF2, 0x253344)
        case .paper:     (0xE2D7BF, 0xF8F5ED, 0xFFFDF8, 0xEEEAE0, 0x39352E)
        case .graphite:  (0x101113, 0x1E1F22, 0x36383E, 0x2A2B2F, 0xE4E4E7)
        case .slate:     (0x18202A, 0x303841, 0x404C59, 0x252C34, 0xE8EDF2)
        case .sandstone: (0x181512, 0x2B2825, 0x49423B, 0x37332F, 0xE8E3DA)
        }
    }
}

struct PalettePreferences: Equatable, Sendable, Codable {
    var light: Palette = .white
    var dark: Palette = .graphite
    private var levels: [String: Int] = [:]

    subscript(palette: Palette) -> Int {
        get { levels[palette.rawValue] ?? 0 }
        set {
            let value = min(palette.range.upperBound, max(palette.range.lowerBound, newValue))
            levels[palette.rawValue] = value == 0 ? nil : value
        }
    }

    static let key = "tinyedit.palettes"

    func save(to defaults: UserDefaults = .standard) {
        defaults.set(try? JSONEncoder().encode(self), forKey: Self.key)
    }

    static func load(_ data: Data?) -> Self {
        guard let data, let saved = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        var result = Self()
        if !saved.light.dark { result.light = saved.light }
        if saved.dark.dark { result.dark = saved.dark }
        for palette in Palette.allCases { result[palette] = saved[palette] }
        return result
    }
}

/// Linear sRGB. Interpolate in equal CIE L* steps along the line between the two anchors.
private struct RGB {
    let channels: SIMD3<Double>

    init(_ hex: UInt32) {
        func linear(_ byte: UInt32) -> Double {
            let x = Double(byte & 255) / 255
            return x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4)
        }
        channels = SIMD3(linear(hex >> 16), linear(hex >> 8), linear(hex))
    }

    init(_ value: SIMD3<Double>) {
        channels = value.clamped(lowerBound: .zero, upperBound: .one)
    }

    var luminance: Double { channels.x * 0.2126 + channels.y * 0.7152 + channels.z * 0.0722 }

    func toward(_ end: RGB, fraction: Double) -> RGB {
        func lightness(_ y: Double) -> Double {
            y > 0.008856 ? 116 * cbrt(y) - 16 : 903.3 * y
        }
        let l = lightness(luminance) + fraction * (lightness(end.luminance) - lightness(luminance))
        return mixed(end, target: l > 8 ? pow((l + 16) / 116, 3) : l / 903.3)
    }

    /// Preserve the original surface offsets in sRGB. Linear offsets would crush
    /// the Slate title bar to black and erase the current line at brighter levels.
    func shifted(from old: RGB, to new: RGB) -> RGB {
        func component(_ i: Int) -> Double {
            let x = gamma(channels[i]) + gamma(new.channels[i]) - gamma(old.channels[i])
            return x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4)
        }
        return RGB(SIMD3(component(0), component(1), component(2)))
    }

    private func mixed(_ other: RGB, target: Double) -> RGB {
        let delta = other.luminance - luminance
        guard abs(delta) > 1e-9 else { return self }
        return RGB(channels + (other.channels - channels) * ((target - luminance) / delta))
    }

    func readable(on background: RGB, dark: Bool, minimum: Double) -> RGB {
        let bound = (background.luminance + 0.05) * (dark ? minimum : 1 / minimum) - 0.05
        if dark { return luminance >= bound ? self : mixed(RGB(0xFFFFFF), target: bound) }
        return luminance <= bound ? self : mixed(RGB(0), target: bound)
    }

    private func gamma(_ x: Double) -> Double {
        x <= 0.0031308 ? 12.92 * x : 1.055 * pow(x, 1 / 2.4) - 0.055
    }

    var color: NSColor {
        return NSColor(srgbRed: gamma(channels.x), green: gamma(channels.y), blue: gamma(channels.z), alpha: 1)
    }
}

struct ResolvedPalette: Sendable {
    private let colors: [NSColor]
    subscript(_ token: ThemeToken) -> NSColor { colors[token.rawValue] }

    init(_ palette: Palette, level: Int) {
        let p = palette.colors
        let dark = palette.dark
        let end = level < 0 ? palette.range.lowerBound : palette.range.upperBound
        let background = level == 0 ? RGB(p.base) : RGB(p.base).toward(
            RGB(level < 0 ? p.low : p.high), fraction: Double(level) / Double(end))
        let chrome = RGB(p.chrome).shifted(from: RGB(p.base), to: background)
        let original = RGB(ThemeToken.editorBackground.hex(dark))
        let originalChrome = RGB(ThemeToken.chromeBackground.hex(dark))
        let line = RGB(ThemeToken.currentLine.hex(dark)).shifted(from: original, to: background)
        let selection = RGB(ThemeToken.textSelection.hex(dark)).shifted(from: original, to: background)
        let match = RGB(ThemeToken.findMatchCurrent.hex(dark)).shifted(from: original, to: background)
        let faintest = (chrome.luminance > background.luminance) == dark ? chrome : background
        colors = ThemeToken.allCases.map { token in
            let base = RGB(token.hex(dark))
            switch token {
            case .editorBackground: return background.color
            case .chromeBackground: return chrome.color
            case .textPrimary: return RGB(p.text).readable(on: faintest, dark: dark, minimum: 7).color
            case .textSecondary: return base.readable(on: faintest, dark: dark, minimum: 4.5).color
            case .gutterText, .textTertiary: return base.readable(on: faintest, dark: dark, minimum: 3).color
            case .onAccent: return base.color
            case .accent, .warning, .error, .success, .changeAdded, .changeModified, .changeDeleted:
                return base.readable(on: faintest, dark: dark, minimum: 3).color
            case .separator, .tabSelectedBackground, .tabHoverBackground, .controlRaised, .warningBackground:
                return base.shifted(from: originalChrome, to: chrome).color
            case .syntaxKeyword, .syntaxString, .syntaxNumber, .syntaxComment, .syntaxLiteral, .syntaxKey,
                 .syntaxEntity, .syntaxAttribute, .syntaxCode, .syntaxPreprocessor, .syntaxAdded, .syntaxRemoved:
                // Keep syntax legible on the current line and under stronger transient highlights.
                return base.readable(on: line, dark: dark, minimum: 4.5)
                    .readable(on: selection, dark: dark, minimum: 3)
                    .readable(on: match, dark: dark, minimum: 3).color
            default:
                return base.shifted(from: original, to: background).color
            }
        }
    }
}
