import AppKit
import Combine
import SwiftUI

/// Browsing only recolors a short, fixed sample. Clicking a preset applies
/// it to open windows, with independent day/night choices in System mode.
struct ThemeGallery: View {
    @ObservedObject var appearanceController: LighTxtAppearanceController
    @ObservedObject var fontController: LighTxtFontController
    @Environment(\.colorScheme) private var colorScheme
    @StateObject private var state = GalleryState()

    private final class GalleryState: ObservableObject {
        @Published var sample: PreviewFormat = .json
        @Published var hover: ThemePreset?
        @Published var previewDark: Bool?
        @Published var editing: ThemePreset?
        @Published var draft: [String: UInt32] = [:]
    }

    private var system: Bool { appearanceController.selectedMode == .system }

    private var selected: ThemePreset {
        let dark = system ? state.previewDark ?? (colorScheme == .dark) : appearanceController.selectedMode == .dark
        return appearanceController.themes.preset(dark: dark)
    }

    private func customized(_ preset: ThemePreset) -> ThemePreset {
        preset.applying(appearanceController.themes.overrides[preset.id])
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Appearance").font(.headline)
                Spacer()
                Picker("Appearance", selection: Binding(
                    get: { appearanceController.selectedMode },
                    set: { appearanceController.selectMode($0) }
                )) {
                    ForEach(LighTxtAppearanceMode.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 240)
            }
            .onChange(of: appearanceController.selectedMode) { state.previewDark = nil }
            .onChange(of: colorScheme) { state.previewDark = nil }

            ThemeSample(palette: customized(state.hover ?? selected), font: fontController.selectedChoice, format: $state.sample)
            themeRows(ThemePreset.light, dark: false)
            themeRows(ThemePreset.dark, dark: true)

            HStack {
                if system {
                    Text("LighTxt switches between your two themes with macOS.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Syntax Colors…") {
                    if state.sample == .table { state.sample = .json }
                    state.draft = appearanceController.themes.overrides[selected.id] ?? [:]
                    state.editing = selected
                }
                .help("Edit the syntax colors for \(selected.name)")
            }
        }
        .sheet(item: $state.editing) { preset in
            SyntaxColorSheet(
                preset: preset, font: fontController.selectedChoice, format: $state.sample,
                draft: $state.draft
            ) { appearanceController.setSyntaxColors($0, for: preset) }
        }
    }

    private func themeRows(_ presets: [ThemePreset], dark: Bool) -> some View {
        let selectedID = appearanceController.themes.preset(dark: dark).id
        return VStack(alignment: .leading, spacing: 6) {
            Label(dark ? "Dark themes" : "Light themes", systemImage: dark ? "moon" : "sun.max")
                .font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 4), spacing: 7) {
                ForEach(presets) { preset in
                    let isSelected = preset.id == selectedID && (system || dark == selected.isDark)
                    Button {
                        appearanceController.selectTheme(preset)
                        state.previewDark = dark
                    } label: {
                        ThemeSwatch(palette: customized(preset), selected: isSelected, hovered: state.hover?.id == preset.id)
                    }
                    .buttonStyle(.plain)
                    .onHover { inside in
                        if inside { state.hover = preset }
                        else if state.hover?.id == preset.id { state.hover = nil }
                    }
                    .accessibilityLabel("\(preset.name) \(dark ? "dark" : "light") theme")
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
        }
    }
}

private struct ThemeSwatch: View {
    let palette: ThemePreset
    let selected: Bool
    let hovered: Bool

    var body: some View {
        HStack(spacing: 6) {
            Canvas { context, _ in
                func bar(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ token: ThemeToken) {
                    let rect = CGRect(x: x, y: y, width: width, height: 2.5)
                    context.fill(Path(roundedRect: rect, cornerRadius: 1), with: .color(Color(nsColor: palette[token])))
                }
                bar(5, 6, 32, .keyword)
                bar(9, 11, 9, .key)
                bar(20, 11, 15, .string)
                bar(9, 16, 16, .key)
                bar(27, 16, 10, .number)
                bar(5, 21, 15, .literal)
                bar(22, 21, 7, .comment)
            }
            .frame(width: 43, height: 30)
            .background(Color(nsColor: palette.editorBackground), in: RoundedRectangle(cornerRadius: 5))
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(.primary.opacity(0.14)))
            Text(palette.name).font(.callout.weight(.medium)).lineLimit(1)
                .minimumScaleFactor(0.9).frame(maxWidth: .infinity, alignment: .leading)
            if selected {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.accentColor)
            }
        }
        .padding(.horizontal, 7)
        .frame(height: 42)
        .background(selected ? Color.accentColor.opacity(0.10) : Color.primary.opacity(hovered ? 0.08 : 0.035),
                    in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(
            selected ? Color.accentColor : Color.primary.opacity(hovered ? 0.20 : 0.08),
            lineWidth: selected ? 1.5 : 1
        ))
        .contentShape(Rectangle())
    }
}

private enum PreviewFormat: String, CaseIterable {
    case json = "JSON", sql = "SQL", markdown = "Markdown", table = "Table"

    var sample: (type: SyntaxFileType, text: String) {
        switch self {
        case .json: (.json, """
            {
              "station": "Harbor",
              "temperature": 21.4,
              "online": true
            }
            """)
        case .sql: (.sql, """
            -- Warm stations
            SELECT station, temp
            FROM readings
            WHERE temp > 20
            ORDER BY station;
            """)
        case .markdown: (.markdown, """
            # Field notes
            **Harbor** is online.
            - Check `temperature`
            - View [log](log.md)
            > Reading at noon
            """)
        case .table: (.csv, "")
        }
    }
}

private struct ThemeSample: View {
    let palette: ThemePreset
    let font: LighTxtEditorFontChoice
    @Binding var format: PreviewFormat
    @ObservedObject private var settings = LighTxtSettings.shared

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("\(palette.name) \(palette.isDark ? "Dark" : "Light")")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(Color(nsColor: palette.primaryText))
                Spacer()
                Picker("Preview format", selection: $format) {
                    ForEach(PreviewFormat.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                .environment(\.colorScheme, palette.isDark ? .dark : .light)
            }
            .padding(.horizontal, 12).padding(.vertical, 7)
            .background(Color(nsColor: palette.chromeBackground))
            Rectangle().fill(Color(nsColor: palette.separator)).frame(height: 1)
            if format == .table {
                table
            } else {
                source
            }
        }
        .background(Color(nsColor: palette.editorBackground))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.primary.opacity(0.14)))
    }

    private var source: some View {
        let sample = format.sample
        let lines = sample.text.components(separatedBy: "\n")
        let gutter = settings.editor.pointSize + 24
        return VStack(alignment: .leading, spacing: settings.editor.spacing) {
            ForEach(lines.indices, id: \.self) { line in
                HStack(alignment: .firstTextBaseline, spacing: 0) {
                    if settings.editor.showLineNumbers {
                        Text(String(line + 1))
                            .foregroundStyle(Color(nsColor: palette.secondaryText))
                            .frame(width: gutter)
                    }
                    Text(highlighted(lines[line], as: sample.type))
                        .foregroundStyle(Color(nsColor: palette.primaryText))
                        .padding(.horizontal, 14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .background(line == 1 && settings.editor.highlightCurrentLine
                            ? Color(nsColor: palette.currentLine) : Color.clear)
            }
        }
        .padding(.vertical, 10)
        .font(Font(font.font(ofSize: settings.editor.pointSize)))
        .frame(minHeight: 108)
        .background(alignment: .leading) {
            if settings.editor.showLineNumbers {
                Color(nsColor: palette.gutterBackground).frame(width: gutter)
            }
        }
    }

    private func highlighted(_ line: String, as type: SyntaxFileType) -> AttributedString {
        let spans = ViewportSyntaxHighlighter.highlight(Data(line.utf8), as: type).spans
        var result = AttributedString(line)
        for span in spans {
            let start = line.utf8.index(line.startIndex, offsetBy: span.range.start)
            let end = line.utf8.index(start, offsetBy: span.range.length)
            if let range = Range(start..<end, in: result) {
                result[range].foregroundColor = Color(nsColor: palette[SyntaxPalette.token(for: span.kind)])
                switch span.kind {
                case .heading, .keyword, .key, .tag:
                    result[range].font = Font(font.font(ofSize: settings.editor.pointSize, emphasized: true))
                default: break
                }
            }
        }
        return result
    }

    private var table: some View {
        let rows = [["Station", "Temperature", "Online"], ["Harbor Point", "21.4", "Yes"],
                    ["Pine Ridge", "18.7", "Yes"], ["North Pier", "16.2", "No"]]
        return VStack(spacing: 0) {
            ForEach(rows.indices, id: \.self) { index in
                HStack(spacing: 0) {
                    ForEach(rows[index], id: \.self) { value in
                        Text(value)
                            .padding(.horizontal, 14)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .font(.system(size: 12, weight: index == 0 ? .semibold : .regular))
                .foregroundStyle(Color(nsColor: palette.primaryText))
                .frame(height: settings.tables.density.rowHeight(standard: 27))
                .background(Color(nsColor: index == 0 || (index.isMultiple(of: 2) && settings.tables.alternatingRows)
                    ? palette.gutterBackground : palette.editorBackground))
            }
        }
    }
}

private extension ThemeToken {
    var title: String {
        switch self {
        case .key: "Keys"
        case .string: "Strings"
        case .number: "Numbers"
        case .keyword: "Keywords"
        case .literal: "Boolean & null"
        case .comment: "Comments"
        case .punctuation: "Punctuation"
        case .tag: "Tags"
        case .entity: "Entities"
        case .heading: "Headings"
        case .link: "Links & emphasis"
        case .code: "Code"
        case .list: "Lists"
        case .error: "Errors"
        }
    }
}

/// Keep continuous color-panel edits local to the sample. Apply commits all
/// changed roles at once so dragging a slider cannot repaint every document.
private struct SyntaxColorSheet: View {
    let preset: ThemePreset
    let font: LighTxtEditorFontChoice
    @Binding var format: PreviewFormat
    @Binding var draft: [String: UInt32]
    let apply: ([String: UInt32]) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Syntax Colors").font(.title2.weight(.semibold))
            ThemeSample(palette: preset.applying(draft), font: font, format: $format)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 24), count: 3), spacing: 10) {
                ForEach(ThemeToken.allCases, id: \.self) { role in
                    HStack {
                        Text(role.title)
                        Spacer()
                        ColorPicker(role.title, selection: color(role), supportsOpacity: false)
                            .labelsHidden()
                    }
                }
            }
            Divider()
            HStack {
                Button("Restore Preset") { draft.removeAll() }.disabled(draft.isEmpty)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Apply") { apply(draft); dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(24).frame(width: 600)
    }

    private func color(_ role: ThemeToken) -> Binding<Color> {
        Binding {
            Color(nsColor: preset.applying(draft)[role])
        } set: { color in
            guard let rgb = NSColor(color).usingColorSpace(.sRGB) else { return }
            func channel(_ value: CGFloat) -> UInt32 { UInt32((min(1, max(0, value)) * 255).rounded()) }
            draft[role.rawValue] = (channel(rgb.redComponent) << 16) | (channel(rgb.greenComponent) << 8)
                | channel(rgb.blueComponent)
        }
    }
}
