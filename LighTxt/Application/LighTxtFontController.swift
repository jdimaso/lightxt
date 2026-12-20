import AppKit
import Combine

enum LighTxtEditorFontChoice: RawRepresentable, Hashable, Sendable {
    case systemMonospaced
    case menlo
    case systemSans
    case georgia
    case family(String)

    static let quickChoices: [Self] = [.systemMonospaced, .menlo, .systemSans, .georgia]

    // Preserve existing stored choices and menu identifiers.
    var rawValue: String {
        switch self {
        case .systemMonospaced: "systemMonospaced"
        case .menlo: "menlo"
        case .systemSans: "systemSans"
        case .georgia: "georgia"
        case .family(let name): "family." + name
        }
    }

    init?(rawValue: String) {
        if let choice = Self.quickChoices.first(where: { $0.rawValue == rawValue }) {
            self = choice
        } else if rawValue.hasPrefix("family."), rawValue.count > 7 {
            self = .family(String(rawValue.dropFirst(7)))
        } else {
            return nil
        }
    }

    static let defaultChoice: Self = .systemMonospaced

    var title: String {
        switch self {
        case .systemMonospaced: "System Mono"
        case .menlo: "Menlo"
        case .systemSans: "System Sans"
        case .georgia: "Georgia"
        case .family(let name): name
        }
    }

    var menuIdentifier: NSUserInterfaceItemIdentifier {
        NSUserInterfaceItemIdentifier("LighTxt.Font.\(rawValue)")
    }

    @MainActor
    func font(ofSize size: CGFloat, emphasized: Bool = false) -> NSFont {
        switch self {
        case .systemMonospaced:
            return NSFont.monospacedSystemFont(
                ofSize: size,
                weight: emphasized ? .semibold : .regular
            )
        case .menlo:
            let name = emphasized ? "Menlo-Bold" : "Menlo-Regular"
            return NSFont(name: name, size: size)
                ?? NSFont.monospacedSystemFont(
                    ofSize: size,
                    weight: emphasized ? .semibold : .regular
                )
        case .systemSans:
            return NSFont.systemFont(
                ofSize: size,
                weight: emphasized ? .semibold : .regular
            )
        case .family(let family):
            let descriptor = NSFontDescriptor(fontAttributes: [.family: family])
            let base = NSFont(descriptor: descriptor, size: size)
                ?? NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
            return emphasized ? NSFontManager.shared.convert(base, toHaveTrait: .boldFontMask) : base
        case .georgia:
            let name = emphasized ? "Georgia-Bold" : "Georgia"
            return NSFont(name: name, size: size)
                ?? NSFont.systemFont(
                    ofSize: size,
                    weight: emphasized ? .semibold : .regular
                )
        }
    }

    @MainActor
    static func persisted(in defaults: UserDefaults = .standard) -> Self {
        guard let rawValue = defaults.string(forKey: LighTxtFontController.preferenceKey),
              let choice = Self(rawValue: rawValue) else { return .defaultChoice }
        return choice
    }
}

extension Notification.Name {
    static let lighTxtEditorFontDidChange = Notification.Name("LighTxt.EditorFontDidChange")
}

/// Owns the lightweight, application-wide editor font preference. Existing
/// editor viewports receive a notification and repaint in place; future
/// windows read the same persisted choice without materializing more text.
@MainActor
final class LighTxtFontController: NSObject, NSMenuItemValidation, ObservableObject {
    static let preferenceKey = "LighTxt.editorFont"
    static let notificationChoiceKey = "choice"

    private let defaults: UserDefaults
    private let notificationCenter: NotificationCenter
    @Published private(set) var selectedChoice: LighTxtEditorFontChoice

    override convenience init() {
        self.init(defaults: .standard, notificationCenter: .default)
    }

    init(defaults: UserDefaults, notificationCenter: NotificationCenter) {
        self.defaults = defaults
        self.notificationCenter = notificationCenter
        selectedChoice = LighTxtEditorFontChoice.persisted(in: defaults)
        super.init()
    }

    @objc func selectEditorFont(_ sender: NSMenuItem) {
        guard let choice = choice(representedBy: sender) else { return }
        select(choice)
        updateCheckmarks(in: sender.menu)
    }

    func select(_ choice: LighTxtEditorFontChoice) {
        guard choice != selectedChoice else { return }
        selectedChoice = choice
        defaults.set(choice.rawValue, forKey: Self.preferenceKey)
        notificationCenter.post(
            name: .lighTxtEditorFontDidChange,
            object: self,
            userInfo: [Self.notificationChoiceKey: choice.rawValue]
        )
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard menuItem.action == #selector(selectEditorFont(_:)),
              let choice = choice(representedBy: menuItem) else { return true }
        menuItem.state = choice == selectedChoice ? .on : .off
        return true
    }

    private func updateCheckmarks(in menu: NSMenu?) {
        menu?.items.forEach { item in
            guard let choice = choice(representedBy: item) else { return }
            item.state = choice == selectedChoice ? .on : .off
        }
    }

    private func choice(representedBy menuItem: NSMenuItem) -> LighTxtEditorFontChoice? {
        guard let rawValue = menuItem.representedObject as? String else { return nil }
        return LighTxtEditorFontChoice(rawValue: rawValue)
    }
}
