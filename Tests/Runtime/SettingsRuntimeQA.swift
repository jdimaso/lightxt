#if LIGHTXT_STANDALONE_SETTINGS_QA
import AppKit

@main
@MainActor
struct SettingsRuntimeQA {
    static func main() throws {
        let app = NSApplication.shared
        let domain = "LighTxt.Settings.QA." + UUID().uuidString
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        let output = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let settings = LighTxtSettings(defaults: defaults)
        precondition(settings.editor == EditorPreferences() && settings.tables == TablePreferences())
        precondition(settings.files == FilePreferences() && settings.search == SearchPreferences())
        settings.editor.wordWrap = true
        settings.editor.fontSize = 17
        settings.density = .compact
        settings.tables.statistics.remove(.median)
        settings.files.json = .source
        settings.files.readOnly = true
        settings.search.rememberHistory = true
        SearchHistory.record("private", preferences: settings.search, in: defaults)
        let restored = LighTxtSettings(defaults: defaults)
        precondition(restored.editor == settings.editor && restored.tables == settings.tables)
        precondition(restored.files == settings.files && restored.search == settings.search)
        precondition(restored.density == .compact && SearchHistory.entries(in: defaults) == ["private"])
        restored.search.rememberHistory = false
        precondition(SearchHistory.entries(in: defaults).isEmpty)
        defaults.set(Data([0]), forKey: "LighTxt.settings.editor")
        let repaired = LighTxtSettings(defaults: defaults)
        precondition(repaired.editor == EditorPreferences() && repaired.tables == settings.tables)

        let font = LighTxtFontController(defaults: defaults, notificationCenter: .default)
        font.select(.family("Helvetica"))
        precondition(LighTxtEditorFontChoice.persisted(in: defaults) == .family("Helvetica"))
        precondition(font.selectedChoice.font(ofSize: 15).familyName == "Helvetica")
        font.select(.defaultChoice)
        let appearance = LighTxtAppearanceController(defaults: defaults, application: app)
        appearance.applySelectedMode()
        let controller = SettingsWindowController(appearanceController: appearance, fontController: font)
        guard let window = controller.window, let toolbar = window.toolbar else { fatalError("No settings window") }
        precondition(toolbar.items.count == SettingsWindowController.Pane.allCases.count)
        for pane in SettingsWindowController.Pane.allCases {
            guard let item = toolbar.items.first(where: { $0.itemIdentifier == pane.identifier }),
                  let action = item.action else { fatalError("Missing toolbar item") }
            precondition(app.sendAction(action, to: item.target, from: item))
            precondition(toolbar.selectedItemIdentifier == pane.identifier && window.title == pane.rawValue)
            try capture(window, url: output.appendingPathComponent(pane.rawValue + ".png"))
        }
        // This offscreen window does not automatically inherit a live
        // application appearance until ordered front.
        window.appearance = NSAppearance(named: .darkAqua)
        appearance.selectTheme(ThemePreset.dark[1])
        controller.selectPane(.appearance)
        try capture(window, url: output.appendingPathComponent("Dark.png"))
        window.close()
        print("Settings QA passed across five toolbar sections, both appearances, persistence, fonts and history clearing.")
    }

    private static func capture(_ window: NSWindow, url: URL) throws {
        guard let content = window.contentView else { fatalError("Missing pane") }
        window.layoutIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        content.layoutSubtreeIfNeeded()
        precondition(content.bounds.width > 600 && content.bounds.height > 400)
        guard let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds) else {
            fatalError("No settings image")
        }
        content.cacheDisplay(in: content.bounds, to: bitmap)
        try bitmap.representation(using: .png, properties: [:])!.write(to: url)
    }
}
#endif
