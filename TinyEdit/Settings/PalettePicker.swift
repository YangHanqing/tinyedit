import SwiftUI

struct PalettePicker: View {
    @Environment(AppState.self) private var appState
    let dark: Bool
    @State private var dragging = false

    private var preferences: PalettePreferences { appState.settings.palettes }
    private var selected: Palette { dark ? preferences.dark : preferences.light }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(dark ? String(localized: "Dark Palette") : String(localized: "Light Palette"))
                .fontWeight(.medium)
            HStack(spacing: 14) {
                ForEach(Palette.allCases.filter { $0.dark == dark }, id: \.self) { palette in
                    let active = palette == selected
                    Button {
                        var next = preferences
                        if dark { next.dark = palette } else { next.light = palette }
                        appState.updatePalettes(next)
                    } label: {
                        VStack(spacing: 6) {
                            PaletteSample(palette: palette, level: preferences[palette])
                                .clipShape(RoundedRectangle(cornerRadius: 7))
                                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.separator, lineWidth: 0.5))
                                .overlay(RoundedRectangle(cornerRadius: 9).inset(by: -2)
                                    .stroke(active ? Color.accent : .clear, lineWidth: 2))
                            Text(palette.title)
                                .font(.callout)
                                .overlay(alignment: .trailing) {
                                    if active {
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundStyle(Color.accent).offset(x: 18)
                                    }
                                }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(palette.title)
                    .accessibilityAddTraits(active ? .isSelected : [])
                }
            }
            HStack(spacing: 10) {
                Text("Brightness")
                Image(systemName: "sun.min").accessibilityHidden(true)
                Slider(value: Binding(get: { Double(preferences[selected]) },
                                      set: { setLevel(Int($0.rounded())) }),
                       in: Double(selected.range.lowerBound)...Double(selected.range.upperBound),
                       onEditingChanged: { editing in
                           dragging = editing
                           if !editing {
                               if abs(preferences[selected]) == 1 { setLevel(0) }
                               appState.settings.palettes.save()
                           }
                       })
                    .labelsHidden()
                    .frame(maxWidth: .infinity)
                    .accessibilityLabel("Brightness")
                Image(systemName: "sun.max").accessibilityHidden(true)
                Button("Reset") { setLevel(0) }
                    .controlSize(.small)
                    .opacity(preferences[selected] == 0 ? 0 : 1)
                    .disabled(preferences[selected] == 0)
            }
            .font(.callout)
        }
        .padding(.vertical, 4)
    }

    private func setLevel(_ value: Int) {
        var next = preferences
        next[selected] = value
        appState.updatePalettes(next, save: !dragging)
    }
}

private struct PaletteSample: View {
    let palette: Palette
    let level: Int

    var body: some View {
        let colors = ResolvedPalette(palette, level: level)
        let color: (ThemeToken) -> Color = { Color(nsColor: colors[$0]) }
        VStack(spacing: 0) {
            HStack(spacing: 3) {
                ForEach(0..<3, id: \.self) { _ in
                    Circle().fill(color(.textTertiary).opacity(0.55)).frame(width: 5, height: 5)
                }
                RoundedRectangle(cornerRadius: 3).fill(color(.tabSelectedBackground))
                    .frame(width: 44, height: 9).padding(.leading, 5)
                Spacer()
            }
            .padding(.horizontal, 8).frame(height: 17).background(color(.chromeBackground))
            HStack(spacing: 9) {
                Text(verbatim: "1").foregroundStyle(color(.gutterText))
                Text(verbatim: "Aa").foregroundStyle(color(.textPrimary))
                Text(verbatim: "123").foregroundStyle(color(.syntaxNumber))
                    .padding(.horizontal, 2).background(color(.textSelection))
                Spacer()
            }
            .padding(.horizontal, 9).frame(height: 18).background(color(.currentLine)).padding(.top, 5)
            HStack(spacing: 9) {
                Text(verbatim: "2").foregroundStyle(color(.gutterText))
                Text(verbatim: "\"Hello\"").foregroundStyle(color(.syntaxString))
                Spacer()
            }
            .padding(.horizontal, 9).frame(height: 18).padding(.bottom, 6)
        }
        .font(.system(size: 12, design: .monospaced))
        .background(color(.editorBackground))
        .accessibilityHidden(true)
    }
}
