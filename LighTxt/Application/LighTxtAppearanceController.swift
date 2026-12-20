import AppKit
import Combine

enum LighTxtAppearanceMode: String, CaseIterable, Sendable {
    case light
    case dark
    case system

    var title: String {
        switch self {
        case .light: "Light"
        case .dark: "Dark"
        case .system: "System"
        }
    }

    var menuIdentifier: NSUserInterfaceItemIdentifier {
        switch self {
        case .light: NSUserInterfaceItemIdentifier("LighTxt.Appearance.Light")
        case .dark: NSUserInterfaceItemIdentifier("LighTxt.Appearance.Dark")
        case .system: NSUserInterfaceItemIdentifier("LighTxt.Appearance.System")
        }
    }

    var applicationAppearance: NSAppearance? {
        switch self {
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        case .system: nil
        }
    }
}

/// Owns the application-wide appearance preference. Applying the choice at
/// the NSApplication level lets every current and future document window use
/// the same effective appearance, while System continues to follow macOS.
@MainActor
final class LighTxtAppearanceController: NSObject, NSMenuItemValidation, ObservableObject {
    static let preferenceKey = "LighTxt.appearanceMode"
    private static let themeKey = "LighTxt.settings.themes"

    private let defaults: UserDefaults
    private let application: NSApplication
    @Published private(set) var selectedMode: LighTxtAppearanceMode
    @Published private(set) var themes: ThemeSelection

    override convenience init() {
        self.init(defaults: .standard, application: .shared)
    }

    init(defaults: UserDefaults, application: NSApplication) {
        self.defaults = defaults
        self.application = application
        themes = defaults.data(forKey: Self.themeKey).flatMap {
            try? JSONDecoder().decode(ThemeSelection.self, from: $0)
        } ?? ThemeSelection()
        if let stored = defaults.string(forKey: Self.preferenceKey),
           let mode = LighTxtAppearanceMode(rawValue: stored) {
            selectedMode = mode
        } else {
            selectedMode = .light
        }
        super.init()
    }

    func applySelectedMode() {
        ThemeCatalog.install(themes)
        application.appearance = selectedMode.applicationAppearance
    }

    @objc func selectAppearance(_ sender: NSMenuItem) {
        guard let mode = mode(representedBy: sender) else { return }
        selectMode(mode)
        updateCheckmarks(in: sender.menu)
    }

    func selectMode(_ mode: LighTxtAppearanceMode) {
        guard mode != selectedMode else { return }
        selectedMode = mode
        defaults.set(mode.rawValue, forKey: Self.preferenceKey)
        applySelectedMode()
    }

    func selectTheme(_ preset: ThemePreset) {
        var selection = themes
        if preset.isDark { selection.darkID = preset.id }
        else { selection.lightID = preset.id }
        let mode: LighTxtAppearanceMode = preset.isDark ? .dark : .light
        update(selection, mode: selectedMode == .system ? .system : mode)
    }

    func setSyntaxColors(_ colors: [String: UInt32], for preset: ThemePreset) {
        var selection = themes
        selection.overrides[preset.id] = colors.isEmpty ? nil : colors
        update(selection, mode: selectedMode)
    }

    func resetThemes() {
        update(ThemeSelection(), mode: .light)
    }

    private func update(_ selection: ThemeSelection, mode: LighTxtAppearanceMode) {
        guard themes != selection else {
            selectMode(mode)
            return
        }
        let dark = application.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let previous = themes.preset(dark: dark).id
        let changed = previous != selection.preset(dark: dark).id
            || themes.overrides[previous] != selection.overrides[previous]
        themes = selection
        if let data = try? JSONEncoder().encode(selection) {
            defaults.set(data, forKey: Self.themeKey)
        }
        if selectedMode != mode { selectMode(mode) }
        else { ThemeCatalog.install(selection) }
        // AppKit handles an actual appearance transition. Editing the
        // inactive half of a System pair needs no document redraw.
        let nowDark = application.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        if changed && dark == nowDark {
            NotificationCenter.default.post(name: .lighTxtThemeDidChange, object: nil)
        }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard menuItem.action == #selector(selectAppearance(_:)),
              let mode = mode(representedBy: menuItem) else { return true }
        menuItem.state = mode == selectedMode ? .on : .off
        return true
    }

    private func updateCheckmarks(in menu: NSMenu?) {
        menu?.items.forEach { item in
            guard let mode = mode(representedBy: item) else { return }
            item.state = mode == selectedMode ? .on : .off
        }
    }

    private func mode(representedBy menuItem: NSMenuItem) -> LighTxtAppearanceMode? {
        guard let rawValue = menuItem.representedObject as? String else { return nil }
        return LighTxtAppearanceMode(rawValue: rawValue)
    }
}
