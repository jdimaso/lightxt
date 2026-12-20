import AppKit
import SwiftUI

/// Lazily created by the Settings command. The preview uses fixed examples,
/// so opening this window never requests bytes from the current document.
@MainActor
final class SettingsWindowController: NSWindowController, NSToolbarDelegate {
    enum Pane: String, CaseIterable {
        case appearance = "Appearance"
        case editor = "Editor"
        case files = "Files & Opening"
        case tables = "Tables & Data"
        case search = "Search"

        var icon: String {
            switch self {
            case .appearance: "paintpalette"
            case .editor: "textformat"
            case .files: "folder"
            case .tables: "tablecells"
            case .search: "magnifyingglass"
            }
        }
        var identifier: NSToolbarItem.Identifier { .init(rawValue) }
    }

    private let appearanceController: LighTxtAppearanceController
    private let fontController: LighTxtFontController

    init(appearanceController: LighTxtAppearanceController, fontController: LighTxtFontController) {
        self.appearanceController = appearanceController
        self.fontController = fontController
        let contentSize = NSSize(width: 738, height: 700)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: contentSize),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.tabbingMode = .disallowed
        window.toolbarStyle = .preference
        window.contentMinSize = NSSize(width: 662, height: 420)
        super.init(window: window)
        let toolbar = NSToolbar(identifier: "LighTxt.Settings")
        toolbar.delegate = self
        toolbar.displayMode = .iconAndLabel
        window.toolbar = toolbar
        selectPane(.appearance)
        window.setContentSize(contentSize)
        window.center()
        window.setFrameAutosaveName("LighTxt.Settings")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        Pane.allCases.map(\.identifier)
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarAllowedItemIdentifiers(toolbar)
    }

    func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarAllowedItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        guard let pane = Pane(rawValue: identifier.rawValue) else { return nil }
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.label = pane.rawValue
        item.image = NSImage(systemSymbolName: pane.icon, accessibilityDescription: pane.rawValue)
        item.target = self
        item.action = #selector(selectToolbarItem(_:))
        return item
    }

    @objc private func selectToolbarItem(_ item: NSToolbarItem) {
        guard let pane = Pane(rawValue: item.itemIdentifier.rawValue) else { return }
        selectPane(pane)
    }

    func selectPane(_ pane: Pane) {
        guard let window else { return }
        window.title = pane.rawValue
        window.toolbar?.selectedItemIdentifier = pane.identifier
        let root = SettingsPane(
            pane: pane, appearanceController: appearanceController, fontController: fontController
        )
        let host = NSHostingView(rootView: root)
        host.sizingOptions = []
        host.frame = window.contentView?.bounds ?? window.contentLayoutRect
        host.autoresizingMask = [.width, .height]
        window.contentView = host
    }
}

@MainActor
private struct SettingsPane: View {
    let pane: SettingsWindowController.Pane
    let appearanceController: LighTxtAppearanceController
    @ObservedObject var fontController: LighTxtFontController
    @ObservedObject private var settings = LighTxtSettings.shared
    @AppStorage("LighTxt.AutomaticallyReloadCleanFiles") private var automaticReload = true
    @State private var confirmReset = false
    @State private var historyEmpty = SearchHistory.entries().isEmpty

    var body: some View {
        VStack(spacing: 0) {
            if pane == .appearance {
                appearance
            } else {
                Form {
                    switch pane {
                    case .editor: editor
                    case .files: files
                    case .tables: tables
                    case .search: search
                    case .appearance: EmptyView()
                    }
                }
                .formStyle(.grouped)
            }
            Divider()
            HStack {
                Spacer()
                Button("Restore Defaults…") { confirmReset = true }
                    .help("Reset only \(pane.rawValue) settings")
                    .alert("Restore \(pane.rawValue) defaults?", isPresented: $confirmReset) {
                        Button("Restore Defaults", role: .destructive, action: reset)
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text(resetMessage)
                    }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private static let families = NSFontManager.shared.availableFontFamilies
        .filter { !["Georgia", "Menlo"].contains($0) }
        .sorted { $0.localizedStandardCompare($1) == .orderedAscending }

    private var appearance: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                ThemeGallery(appearanceController: appearanceController, fontController: fontController)
                Divider()
                HStack(spacing: 12) {
                    Picker("Source font", selection: Binding(
                        get: { fontController.selectedChoice }, set: { fontController.select($0) }
                    )) {
                        ForEach(LighTxtEditorFontChoice.quickChoices, id: \.self) { font in
                            Text(font.title).tag(font)
                        }
                        Divider()
                        ForEach(Self.families, id: \.self) { family in
                            Text(family).tag(LighTxtEditorFontChoice.family(family))
                        }
                    }
                    .frame(maxWidth: 300)
                    Spacer()
                    Stepper("Size  \(settings.editor.fontSize) pt", value: $settings.editor.fontSize, in: 9...30)
                        .fixedSize()
                    Stepper("Line spacing  \(settings.editor.lineSpacing) pt", value: $settings.editor.lineSpacing, in: 0...12)
                        .fixedSize()
                }
                .monospacedDigit()
                HStack {
                    Text("Interface density")
                    Spacer()
                    Picker("Interface density", selection: $settings.density) {
                        ForEach(InterfaceDensity.allCases, id: \.self) { value in
                            Text(value.rawValue.capitalized).tag(value)
                        }
                    }
                    .labelsHidden().pickerStyle(.segmented).frame(width: 320)
                }
            }
            .padding(22)
        }
    }

    @ViewBuilder private var editor: some View {
        Section("Source view") {
            Toggle("Wrap lines to the window", isOn: $settings.editor.wordWrap)
            Toggle("Show line numbers", isOn: $settings.editor.showLineNumbers)
            Toggle("Highlight the current line", isOn: $settings.editor.highlightCurrentLine)
            Toggle("Highlight matching brackets", isOn: $settings.editor.highlightMatchingBrackets)
            Toggle("Show spaces, tabs and line endings", isOn: $settings.editor.showInvisibles)
        }
        Section("Indentation") {
            Stepper("Tab width  \(settings.editor.tabWidth)", value: $settings.editor.tabWidth, in: 1...8)
                .monospacedDigit()
            Toggle("Insert spaces when pressing Tab", isOn: $settings.editor.insertSpaces)
            Toggle("Match the previous line’s indentation", isOn: $settings.editor.autoIndent)
        }
    }

    @ViewBuilder private var files: some View {
        Section("Opening files") {
            Picker("Open documents in", selection: $settings.files.openIn) {
                Text("Automatic").tag(FilePreferences.OpenIn.automatic)
                Text("Tabs").tag(FilePreferences.OpenIn.tabs)
                Text("Separate windows").tag(FilePreferences.OpenIn.windows)
            }
            Picker("At launch", selection: $settings.files.launch) {
                Text("Follow macOS").tag(FilePreferences.Launch.automatic)
                Text("Reopen last task").tag(FilePreferences.Launch.restoreSession)
                Text("Show Open File window").tag(FilePreferences.Launch.home)
            }
            Toggle("Remember my position in each file", isOn: $settings.files.rememberPositions)
            Toggle(isOn: $settings.files.readOnly) {
                Text("Open files as read-only")
                Text("Choose File → Read-Only to allow editing in an individual document.")
            }
            .accessibilityLabel("Open files as read-only")
            .accessibilityHint("Choose File → Read-Only to allow editing in an individual document.")
            Toggle("Automatically reload files without unsaved changes", isOn: $automaticReload)
        }
        Section("Default view by file type") {
            formatPicker("JSON", $settings.files.json)
            formatPicker("JSON Lines", $settings.files.jsonLines)
            formatPicker("CSV, TSV and PSV", $settings.files.csv)
            formatPicker("Markdown", $settings.files.markdown)
            formatPicker("YAML", $settings.files.yaml)
            Picker("Log files", selection: $settings.files.logs) {
                Text("Beginning").tag(FilePreferences.LogPosition.beginning)
                Text("End").tag(FilePreferences.LogPosition.end)
                Text("Follow end of file").tag(FilePreferences.LogPosition.follow)
            }
        }
    }

    private func formatPicker<T>(_ title: String, _ selection: Binding<T>) -> some View
        where T: RawRepresentable & Hashable & CaseIterable, T.RawValue == String {
        Picker(title, selection: selection) {
            ForEach(Array(T.allCases), id: \.self) { value in
                Text(value.rawValue.capitalized).tag(value)
            }
        }
    }

    @ViewBuilder private var tables: some View {
        Section("Table layout") {
            Picker("Row density", selection: $settings.tables.density) {
                Text("Compact").tag(TablePreferences.Density.compact)
                Text("Standard").tag(TablePreferences.Density.standard)
                Text("Comfortable").tag(TablePreferences.Density.roomy)
            }
            Toggle("Alternate row colors", isOn: $settings.tables.alternatingRows)
            Toggle("Freeze the first column in CSV and Parquet", isOn: $settings.tables.freezeFirstColumn)
            Toggle("Fit columns to a sample of values", isOn: $settings.tables.autoSizeColumns)
            Picker("Default column width", selection: $settings.tables.columnWidth) {
                Text("Automatic").tag(0)
                ForEach([96, 120, 160, 200, 240, 320, 400, 480], id: \.self) { value in
                    Text("\(value) pt").tag(value)
                }
            }.disabled(settings.tables.autoSizeColumns)
        }
        Section("Data") {
            Picker("First row of a CSV file", selection: $settings.tables.headerMode) {
                Text("Detect automatically").tag(TablePreferences.HeaderMode.automatic)
                Text("Always use as headers").tag(TablePreferences.HeaderMode.always)
                Text("Always use as data").tag(TablePreferences.HeaderMode.never)
            }
            Toggle("Include headers when copying cells", isOn: $settings.tables.copyWithHeaders)
            Toggle("Distinguish empty, missing and null values", isOn: $settings.tables.distinguishEmptyValues)
        }
        Section("Selection statistics") {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .leading), count: 4), spacing: 12) {
                ForEach(TablePreferences.Statistic.allCases, id: \.self) { statistic in
                    Toggle(statistic.rawValue.capitalized, isOn: Binding(
                        get: { settings.tables.statistics.contains(statistic) },
                        set: { enabled in
                            if enabled { settings.tables.statistics.insert(statistic) }
                            else { settings.tables.statistics.remove(statistic) }
                        }
                    )).toggleStyle(.checkbox)
                }
            }.padding(.vertical, 6)
        }
    }

    @ViewBuilder private var search: some View {
        Section("Find") {
            Toggle("Use selected text when pressing ⌘F", isOn: $settings.search.useSelection)
            Toggle("Match case by default", isOn: $settings.search.caseSensitive)
            Toggle("Remember case, whole word and regex options", isOn: $settings.search.rememberOptions)
            Toggle("Wrap around at the beginning and end", isOn: $settings.search.wrapAround)
            Toggle("Highlight visible matches in Source", isOn: $settings.search.highlightVisibleMatches)
        }
        Section("Recent searches") {
            Toggle(isOn: $settings.search.rememberHistory) {
                Text("Remember the last eight submitted searches")
                Text("Turning this off clears saved searches on this Mac.")
            }
            .accessibilityLabel("Remember the last eight submitted searches")
            .accessibilityHint("Turning this off clears saved searches on this Mac.")
            Button("Clear Search History") { SearchHistory.clear() }
                .disabled(historyEmpty)
                .onReceive(NotificationCenter.default.publisher(for: SearchHistory.didChange)) { _ in
                    historyEmpty = SearchHistory.entries().isEmpty
                }
        }
    }

    private var resetMessage: String {
        switch pane {
        case .appearance: "This resets both themes, custom colors, the source font, spacing and interface density."
        case .files: "This resets opening preferences and clears remembered positions."
        case .search: "This resets Find options and clears search history."
        default: "This affects only the settings in this section."
        }
    }

    private func reset() {
        switch pane {
        case .appearance:
            appearanceController.resetThemes()
            fontController.select(.defaultChoice)
            var editor = settings.editor
            editor.fontSize = EditorPreferences().fontSize
            editor.lineSpacing = EditorPreferences().lineSpacing
            settings.editor = editor
            settings.density = .standard
        case .editor:
            var editor = EditorPreferences()
            editor.fontSize = settings.editor.fontSize
            editor.lineSpacing = settings.editor.lineSpacing
            settings.editor = editor
        case .files:
            settings.files = FilePreferences()
            automaticReload = true
        case .tables: settings.tables = TablePreferences()
        case .search: settings.search = SearchPreferences()
        }
    }
}
