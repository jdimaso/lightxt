import AppKit

enum LighTxtTheme {
    static let editorFont = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
    static let gutterFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
    static let titleFont = NSFont.systemFont(ofSize: 13, weight: .semibold)
    static let detailFont = NSFont.systemFont(ofSize: 11, weight: .regular)

    static let windowBackground = ThemeCatalog.adaptive(\.windowBackground)
    static let editorBackground = ThemeCatalog.adaptive(\.editorBackground)
    static let structureCanvas = ThemeCatalog.adaptive(\.structureCanvas)
    static let chromeBackground = ThemeCatalog.adaptive(\.chromeBackground)
    static let gutterBackground = ThemeCatalog.adaptive(\.gutterBackground)
    static let separator = ThemeCatalog.adaptive(\.separator)
    static let primaryText = ThemeCatalog.adaptive(\.primaryText)
    static let secondaryText = ThemeCatalog.adaptive(\.secondaryText)
    static let accent = ThemeCatalog.adaptive(\.accent)
    static let selection = ThemeCatalog.adaptive(\.selection)
    static let match = ThemeCatalog.adaptive(\.match)
    static let currentLine = ThemeCatalog.adaptive(\.currentLine)
    static let error = ThemeCatalog.adaptive(\.error)
    static let structureKey = ThemeCatalog.adaptive { palette in
        if NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast {
            return palette.isDark ? .white : .black
        }
        return palette.structureKey
    }

    /// Converts an adaptive color into a concrete color using the appearance
    /// of the view that will draw it. This is required before bridging to
    /// CGColor, and keeps attributed text and its surface on the same palette
    /// when a window is attached or macOS changes appearance at runtime.
    static func resolved(_ color: NSColor, for appearance: NSAppearance) -> NSColor {
        var result = color
        appearance.performAsCurrentDrawingAppearance {
            result = color.usingColorSpace(.deviceRGB) ?? color
        }
        return result
    }
}

final class QuietButton: NSButton {
    init(
        title: String,
        symbolName: String? = nil,
        minimumHeight: CGFloat = 28,
        target: AnyObject?,
        action: Selector?
    ) {
        super.init(frame: .zero)
        NotificationCenter.default.addObserver(
            self, selector: #selector(applyResolvedAppearance), name: .lighTxtThemeDidChange, object: nil
        )
        self.title = title
        self.target = target
        self.action = action
        bezelStyle = .rounded
        controlSize = .regular
        isBordered = true
        font = NSFont.systemFont(ofSize: 12, weight: .medium)
        contentTintColor = LighTxtTheme.secondaryText
        if let symbolName, let symbol = NSImage(systemSymbolName: symbolName, accessibilityDescription: title) {
            image = symbol.withSymbolConfiguration(
                NSImage.SymbolConfiguration(pointSize: 12, weight: .medium)
            )
            imagePosition = title.isEmpty ? .imageOnly : .imageLeading
        }
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        heightAnchor.constraint(greaterThanOrEqualToConstant: minimumHeight).isActive = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyResolvedAppearance()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyResolvedAppearance()
    }

    @objc private func applyResolvedAppearance() {
        contentTintColor = LighTxtTheme.resolved(
            LighTxtTheme.secondaryText,
            for: effectiveAppearance
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

extension ByteCountFormatter {
    static let lighTxt: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useAll]
        formatter.countStyle = .file
        formatter.includesUnit = true
        formatter.isAdaptive = true
        return formatter
    }()
}
