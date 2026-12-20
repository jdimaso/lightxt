import AppKit

enum FindBarPresentation {
    case findOnly
    case findAndReplace
}

@MainActor
protocol FindBarViewDelegate: AnyObject {
    /// Sent immediately for each user edit so an older long-running search can
    /// be cancelled while publication of the replacement query stays debounced.
    func findBarSearchWillChange(_ findBar: FindBarView)
    func findBar(
        _ findBar: FindBarView,
        queryDidChange query: String,
        regularExpression: Bool,
        caseSensitive: Bool,
        wholeWords: Bool
    )
    func findBarFindNext(_ findBar: FindBarView, backwards: Bool)
    func findBarFindAll(_ findBar: FindBarView)
    func findBarReplaceCurrent(_ findBar: FindBarView, replacement: String)
    func findBarReplaceAll(_ findBar: FindBarView, replacement: String)
    func findBarDidRequestClose(_ findBar: FindBarView)
}

extension FindBarViewDelegate {
    func findBarSearchWillChange(_ findBar: FindBarView) {}
}

@MainActor
final class FindBarView: NSVisualEffectView, NSSearchFieldDelegate, NSTextFieldDelegate {
    private static let queryDebounceDelay: TimeInterval = 0.30

    weak var findDelegate: FindBarViewDelegate?

    var presentation: FindBarPresentation = .findAndReplace {
        didSet {
            guard oldValue != presentation else { return }
            applyPresentation()
        }
    }

    let searchField = NSSearchField()
    private let replaceField = NSTextField()
    private let regexButton = NSButton(checkboxWithTitle: "Regex", target: nil, action: nil)
    private let caseButton = NSButton(checkboxWithTitle: "Match case", target: nil, action: nil)
    private let wholeWordButton = NSButton(checkboxWithTitle: "Whole word", target: nil, action: nil)
    private let statusLabel = NSTextField(labelWithString: "Search this document")
    private let findLabel = NSTextField(labelWithString: "Find")
    private let replaceLabel = NSTextField(labelWithString: "Replace")
    private let previousButton = NSButton()
    private let nextButton = NSButton()
    private let findAllButton = NSButton()
    private let replaceButton = NSButton()
    private let replaceAllButton = NSButton()
    private let closeButton = NSButton()
    private let firstRow = NSStackView()
    private let secondRow = NSStackView()
    private var pendingChange: DispatchWorkItem?
    private var statusIsError = false
    private var preferences = LighTxtSettings.shared.search

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        material = .headerView
        blendingMode = .withinWindow
        state = .active
        wantsLayer = true
        layer?.borderWidth = 0.5
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Find and replace")
        configureControls()
        applyInitialOptions()
        rebuildHistoryMenu()
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(preferencesChanged), name: .lighTxtSearchDidChange, object: nil)
        center.addObserver(self, selector: #selector(rebuildHistoryMenu), name: SearchHistory.didChange, object: nil)
        center.addObserver(self, selector: #selector(applyResolvedAppearance), name: .lighTxtThemeDidChange, object: nil)
        applyResolvedAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyResolvedAppearance()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyResolvedAppearance()
    }

    var query: String {
        get { searchField.stringValue }
        set {
            searchField.stringValue = newValue
            notifyQueryChanged(immediately: true)
        }
    }

    var replacement: String { replaceField.stringValue }
    var usesRegularExpression: Bool { regexButton.state == .on }
    var isCaseSensitive: Bool { caseButton.state == .on }
    var matchesWholeWords: Bool { wholeWordButton.state == .on }
    var preferredHeight: CGFloat { presentation == .findOnly ? 56 : 104 }

    func applyInitialOptions() {
        guard query.isEmpty else { return }
        let options = preferences.initialOptions()
        applyOptions(
            regularExpression: options.regularExpression,
            caseSensitive: options.caseSensitive, wholeWords: options.wholeWords
        )
    }

    @objc private func preferencesChanged() {
        let previous = preferences
        preferences = LighTxtSettings.shared.search
        if previous.rememberHistory != preferences.rememberHistory {
            rebuildHistoryMenu()
        }
        if previous.caseSensitive != preferences.caseSensitive || previous.rememberOptions != preferences.rememberOptions {
            applyInitialOptions()
        }
    }

    func recordQuery() {
        SearchHistory.record(query, preferences: preferences)
    }

    @objc private func rebuildHistoryMenu() {
        guard preferences.rememberHistory else {
            searchField.searchMenuTemplate = nil
            return
        }
        let menu = NSMenu()
        let recent = SearchHistory.entries()
        if recent.isEmpty {
            menu.addItem(withTitle: "No Recent Searches", action: nil, keyEquivalent: "")
        } else {
            for query in recent {
                let label = query.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
                let item = menu.addItem(
                    withTitle: label.count > 80 ? String(label.prefix(80)) + "…" : label,
                    action: #selector(selectRecentQuery(_:)), keyEquivalent: ""
                )
                item.target = self
                item.representedObject = query
            }
            menu.addItem(.separator())
            menu.addItem(withTitle: "Clear Search History", action: #selector(clearHistory), keyEquivalent: "").target = self
        }
        searchField.searchMenuTemplate = menu
    }

    @objc private func selectRecentQuery(_ sender: NSMenuItem) {
        guard let value = sender.representedObject as? String else { return }
        query = value
        focus(selectAll: true)
    }

    @objc private func clearHistory() {
        SearchHistory.clear()
    }

    func focus(selectAll: Bool = false) {
        window?.makeFirstResponder(searchField)
        if selectAll {
            searchField.currentEditor()?.selectAll(nil)
        }
    }

    func setStatus(_ text: String, isError: Bool = false) {
        statusLabel.stringValue = text
        statusIsError = isError
        applyResolvedAppearance()
        statusLabel.toolTip = text
    }

    /// Restores persisted controls without feeding the values back through the
    /// delegate while the owning session is itself being restored.
    func restoreSearchState(
        query: String,
        regularExpression: Bool,
        caseSensitive: Bool,
        wholeWords: Bool
    ) {
        pendingChange?.cancel()
        pendingChange = nil
        searchField.stringValue = query
        applyOptions(regularExpression: regularExpression, caseSensitive: caseSensitive, wholeWords: wholeWords)
    }

    private func applyOptions(regularExpression: Bool, caseSensitive: Bool, wholeWords: Bool) {
        regexButton.state = regularExpression ? .on : .off
        caseButton.state = caseSensitive ? .on : .off
        wholeWordButton.state = wholeWords && !regularExpression ? .on : .off
        wholeWordButton.isEnabled = !regularExpression
    }

    func controlTextDidChange(_ notification: Notification) {
        guard notification.object as AnyObject? === searchField else { return }
        findDelegate?.findBarSearchWillChange(self)
        notifyQueryChanged(immediately: false)
    }

    func control(
        _ control: NSControl,
        textView: NSTextView,
        doCommandBy commandSelector: Selector
    ) -> Bool {
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            pendingChange?.cancel()
            pendingChange = nil
            findDelegate?.findBarDidRequestClose(self)
            return true
        }
        guard control === searchField,
              commandSelector == #selector(NSResponder.insertNewline(_:)) else {
            return false
        }
        flushPendingQueryChange()
        let backwards = NSApp.currentEvent?.modifierFlags.contains(.shift) == true
        findDelegate?.findBarFindNext(self, backwards: backwards)
        return true
    }

    private func configureControls() {
        searchField.placeholderString = "Search this document"
        searchField.delegate = self
        searchField.sendsSearchStringImmediately = true
        // Use only submitted, size-limited entries from SearchHistory. Do not
        // let AppKit separately persist partially typed queries.
        searchField.maximumRecents = 0
        searchField.recentsAutosaveName = nil
        searchField.setAccessibilityLabel("Find")
        searchField.controlSize = .regular
        searchField.font = NSFont.systemFont(ofSize: 13)
        searchField.toolTip = "Find text in the current document. Return finds next; Shift-Return finds previous."

        replaceField.cell = VerticallyCenteredTextFieldCell(textCell: "")
        replaceField.isBezeled = true
        replaceField.isBordered = true
        replaceField.isEditable = true
        replaceField.drawsBackground = true
        replaceField.placeholderString = "Replacement text"
        replaceField.delegate = self
        replaceField.focusRingType = .exterior
        replaceField.setAccessibilityLabel("Replace with")
        replaceField.controlSize = .regular
        replaceField.font = NSFont.systemFont(ofSize: 13)
        replaceField.toolTip = "Text used by Replace and Replace All. Regex captures use $1, $2, and so on."

        regexButton.target = self
        regexButton.action = #selector(searchOptionChanged(_:))
        regexButton.toolTip = "Treat the search as a regular expression (for example: \\bword\\b or ^name:)"
        regexButton.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        regexButton.controlSize = .regular
        regexButton.setAccessibilityLabel("Use regular expression")

        caseButton.target = self
        caseButton.action = #selector(searchOptionChanged(_:))
        caseButton.toolTip = "Match uppercase and lowercase letters exactly"
        caseButton.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        caseButton.controlSize = .regular
        caseButton.setAccessibilityLabel("Match case")

        wholeWordButton.target = self
        wholeWordButton.action = #selector(searchOptionChanged(_:))
        wholeWordButton.toolTip = "Match complete words only. Regular expressions can use \\b explicitly."
        wholeWordButton.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        wholeWordButton.controlSize = .regular
        wholeWordButton.setAccessibilityLabel("Match whole word")

        statusLabel.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        statusLabel.textColor = LighTxtTheme.secondaryText
        statusLabel.lineBreakMode = .byTruncatingMiddle
        statusLabel.alignment = .right
        statusLabel.setAccessibilityLabel("Find status")

        configureActionButton(
            previousButton,
            title: "Previous",
            symbolName: "chevron.up",
            action: #selector(previousMatch(_:))
        )
        previousButton.toolTip = "Find previous (⇧⌘G)"
        configureActionButton(
            nextButton,
            title: "Next",
            symbolName: "chevron.down",
            action: #selector(nextMatch(_:))
        )
        nextButton.toolTip = "Find next (⌘G)"
        configureActionButton(findAllButton, title: "Find All", action: #selector(findAll(_:)))
        findAllButton.toolTip = "List all matches in the results pane"
        configureActionButton(replaceButton, title: "Replace", action: #selector(replaceCurrent(_:)))
        replaceButton.toolTip = "Replace the selected match"
        configureActionButton(replaceAllButton, title: "Replace All", action: #selector(replaceAll(_:)))
        replaceAllButton.toolTip = "Replace every match as one undoable edit"
        configureActionButton(closeButton, title: "", symbolName: "xmark", action: #selector(close(_:)))
        closeButton.toolTip = "Close find and replace"
        closeButton.setAccessibilityLabel("Close find and replace")

        configureFieldLabel(findLabel)
        configureFieldLabel(replaceLabel)

        [
            findLabel,
            searchField,
            caseButton,
            wholeWordButton,
            regexButton,
            statusLabel,
            closeButton,
        ].forEach { firstRow.addArrangedSubview($0) }
        firstRow.orientation = .horizontal
        firstRow.alignment = .centerY
        firstRow.spacing = 8
        searchField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        firstRow.setHuggingPriority(.defaultLow, for: .horizontal)

        let replacementSpacer = NSView()
        replacementSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        replacementSpacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        [
            replaceLabel,
            replaceField,
            replacementSpacer,
            previousButton,
            nextButton,
            findAllButton,
            replaceButton,
            replaceAllButton,
        ].forEach { secondRow.addArrangedSubview($0) }
        secondRow.orientation = .horizontal
        secondRow.alignment = .centerY
        secondRow.spacing = 8
        replaceField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let rows = NSStackView(views: [firstRow, secondRow])
        rows.translatesAutoresizingMaskIntoConstraints = false
        rows.orientation = .vertical
        rows.alignment = .leading
        rows.spacing = 10
        rows.distribution = .fillEqually
        addSubview(rows)

        let trailing = rows.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12)
        trailing.priority = .defaultHigh
        let bottom = rows.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -11)
        bottom.priority = .defaultHigh
        let minimumSearchWidth = searchField.widthAnchor.constraint(greaterThanOrEqualToConstant: 190)
        minimumSearchWidth.priority = .defaultHigh
        let preferredStatusWidth = statusLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 116)
        preferredStatusWidth.priority = .defaultLow

        NSLayoutConstraint.activate([
            rows.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            trailing,
            rows.topAnchor.constraint(equalTo: topAnchor, constant: 11),
            bottom,
            firstRow.widthAnchor.constraint(equalTo: rows.widthAnchor),
            secondRow.widthAnchor.constraint(equalTo: rows.widthAnchor),
            minimumSearchWidth,
            replaceField.widthAnchor.constraint(equalTo: searchField.widthAnchor),
            findLabel.widthAnchor.constraint(equalToConstant: 54),
            replaceLabel.widthAnchor.constraint(equalTo: findLabel.widthAnchor),
            searchField.heightAnchor.constraint(greaterThanOrEqualToConstant: 30),
            replaceField.heightAnchor.constraint(greaterThanOrEqualToConstant: 30),
            caseButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 30),
            wholeWordButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 30),
            regexButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 30),
            closeButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 30),
            closeButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 30),
            preferredStatusWidth,
        ])

        searchField.nextKeyView = replaceField
        replaceField.nextKeyView = searchField
        applyPresentation()
    }

    private func configureFieldLabel(_ label: NSTextField) {
        label.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        label.textColor = LighTxtTheme.primaryText
        label.alignment = .right
    }

    private func configureActionButton(
        _ button: NSButton,
        title: String,
        symbolName: String? = nil,
        action: Selector
    ) {
        button.title = title
        button.target = self
        button.action = action
        button.bezelStyle = .rounded
        button.controlSize = .regular
        button.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        if let symbolName,
           let symbol = NSImage(systemSymbolName: symbolName, accessibilityDescription: title) {
            button.image = symbol
            button.imagePosition = title.isEmpty ? .imageOnly : .imageLeading
        }
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: 30).isActive = true
    }

    private func applyPresentation() {
        guard !firstRow.arrangedSubviews.isEmpty else { return }
        let findOnly = presentation == .findOnly
        if findOnly {
            previousButton.title = ""
            previousButton.imagePosition = .imageOnly
            previousButton.setAccessibilityLabel("Previous match")
            nextButton.title = ""
            nextButton.imagePosition = .imageOnly
            nextButton.setAccessibilityLabel("Next match")
            findAllButton.title = "All"
            findAllButton.setAccessibilityLabel("Find all")
            [previousButton, nextButton, findAllButton].forEach { button in
                if secondRow.arrangedSubviews.contains(button) {
                    secondRow.removeArrangedSubview(button)
                    button.removeFromSuperview()
                }
                if !firstRow.arrangedSubviews.contains(button) {
                    firstRow.insertArrangedSubview(
                        button,
                        at: max(0, firstRow.arrangedSubviews.count - 1)
                    )
                }
            }
        } else {
            previousButton.title = "Previous"
            previousButton.imagePosition = .imageLeading
            previousButton.setAccessibilityLabel("Previous match")
            nextButton.title = "Next"
            nextButton.imagePosition = .imageLeading
            nextButton.setAccessibilityLabel("Next match")
            findAllButton.title = "Find All"
            findAllButton.setAccessibilityLabel("Find all")
            [previousButton, nextButton, findAllButton].forEach { button in
                if firstRow.arrangedSubviews.contains(button) {
                    firstRow.removeArrangedSubview(button)
                    button.removeFromSuperview()
                }
                if !secondRow.arrangedSubviews.contains(button) {
                    let insertionIndex = max(0, secondRow.arrangedSubviews.count - 2)
                    secondRow.insertArrangedSubview(button, at: insertionIndex)
                }
            }
        }
        secondRow.isHidden = findOnly
        replaceField.isEnabled = !findOnly
        replaceButton.isEnabled = !findOnly
        replaceAllButton.isEnabled = !findOnly
        searchField.nextKeyView = findOnly ? searchField : replaceField
        closeButton.toolTip = findOnly ? "Close find" : "Close find and replace"
        closeButton.setAccessibilityLabel(findOnly ? "Close find" : "Close find and replace")
        setAccessibilityLabel(findOnly ? "Find" : "Find and replace")
        needsLayout = true
    }

    @objc private func applyResolvedAppearance() {
        let appearance = effectiveAppearance
        layer?.borderColor = LighTxtTheme.resolved(
            LighTxtTheme.separator,
            for: appearance
        ).cgColor
        statusLabel.textColor = LighTxtTheme.resolved(
            statusIsError ? LighTxtTheme.error : LighTxtTheme.secondaryText,
            for: appearance
        )
    }

    private func notifyQueryChanged(immediately: Bool) {
        pendingChange?.cancel()
        pendingChange = nil
        if immediately {
            sendQueryChanged()
            return
        }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingChange = nil
            self.sendQueryChanged()
        }
        pendingChange = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Self.queryDebounceDelay,
            execute: work
        )
    }

    private func sendQueryChanged() {
        findDelegate?.findBar(
            self,
            queryDidChange: query,
            regularExpression: usesRegularExpression,
            caseSensitive: isCaseSensitive,
            wholeWords: matchesWholeWords
        )
    }

    /// Return and action buttons should never operate on the previous query
    /// merely because the user acted before the typing debounce elapsed.
    @discardableResult
    func flushPendingQueryChange() -> Bool {
        guard pendingChange != nil else { return false }
        pendingChange?.cancel()
        pendingChange = nil
        sendQueryChanged()
        return true
    }

    @objc private func searchOptionChanged(_ sender: Any?) {
        if sender as AnyObject? === regexButton, usesRegularExpression {
            wholeWordButton.state = .off
            wholeWordButton.isEnabled = false
        } else if !usesRegularExpression {
            wholeWordButton.isEnabled = true
        }
        preferences.remember(.init(
            regularExpression: usesRegularExpression,
            caseSensitive: isCaseSensitive,
            wholeWords: matchesWholeWords
        ))
        notifyQueryChanged(immediately: true)
        focus(selectAll: false)
    }

    @objc private func previousMatch(_ sender: Any?) {
        flushPendingQueryChange()
        findDelegate?.findBarFindNext(self, backwards: true)
    }

    @objc private func nextMatch(_ sender: Any?) {
        flushPendingQueryChange()
        findDelegate?.findBarFindNext(self, backwards: false)
    }

    @objc private func findAll(_ sender: Any?) {
        flushPendingQueryChange()
        findDelegate?.findBarFindAll(self)
    }

    @objc private func replaceCurrent(_ sender: Any?) {
        flushPendingQueryChange()
        findDelegate?.findBarReplaceCurrent(self, replacement: replacement)
    }

    @objc private func replaceAll(_ sender: Any?) {
        flushPendingQueryChange()
        findDelegate?.findBarReplaceAll(self, replacement: replacement)
    }

    @objc private func close(_ sender: Any?) {
        pendingChange?.cancel()
        pendingChange = nil
        findDelegate?.findBarDidRequestClose(self)
    }

#if LIGHTXT_STANDALONE_STRUCTURE_QA || LIGHTXT_RUNTIME_QA
    var qaSecondRowIsHidden: Bool { secondRow.isHidden }
    var qaStatusText: String { statusLabel.stringValue }
    var qaReplaceControlsAreEnabled: Bool {
        replaceField.isEnabled && replaceButton.isEnabled && replaceAllButton.isEnabled
    }
    var qaSearchFieldFrame: NSRect { searchField.convert(searchField.bounds, to: self) }
    var qaReplacementFieldBounds: NSRect { replaceField.bounds }
    var qaReplacementTextDrawingRect: NSRect {
        replaceField.cell?.drawingRect(forBounds: replaceField.bounds) ?? .zero
    }
    var qaFirstRowControlFrames: [NSRect] {
        firstRow.arrangedSubviews
            .filter { !$0.isHidden }
            .map { $0.convert($0.bounds, to: self) }
    }
    var qaVisibleActionLabels: [String] {
        [previousButton, nextButton, findAllButton, replaceButton, replaceAllButton]
            .filter { !$0.isHidden && !$0.ancestors.contains(where: \.isHidden) }
            .compactMap { $0.accessibilityLabel() }
    }
    func qaTypeQuery(_ value: String) {
        searchField.stringValue = value
        controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: searchField))
    }
    func qaActivateNext() { nextMatch(nil) }
    func qaActivateClose() { close(nil) }
#endif
}

private final class VerticallyCenteredTextFieldCell: NSTextFieldCell {
    override func drawingRect(forBounds rect: NSRect) -> NSRect {
        var drawing = super.drawingRect(forBounds: rect)
        let resolvedFont = font ?? NSFont.systemFont(ofSize: NSFont.systemFontSize)
        let lineHeight = ceil(resolvedFont.ascender - resolvedFont.descender + resolvedFont.leading)
        guard drawing.height > lineHeight else { return drawing }
        drawing.origin.y += floor((drawing.height - lineHeight) / 2)
        drawing.size.height = lineHeight
        return drawing
    }

    override func edit(
        withFrame rect: NSRect,
        in controlView: NSView,
        editor textObject: NSText,
        delegate: Any?,
        event: NSEvent?
    ) {
        super.edit(
            withFrame: drawingRect(forBounds: rect),
            in: controlView,
            editor: textObject,
            delegate: delegate,
            event: event
        )
    }

    override func select(
        withFrame rect: NSRect,
        in controlView: NSView,
        editor textObject: NSText,
        delegate: Any?,
        start selStart: Int,
        length selLength: Int
    ) {
        super.select(
            withFrame: drawingRect(forBounds: rect),
            in: controlView,
            editor: textObject,
            delegate: delegate,
            start: selStart,
            length: selLength
        )
    }
}

#if LIGHTXT_STANDALONE_STRUCTURE_QA || LIGHTXT_RUNTIME_QA
private extension NSView {
    var ancestors: [NSView] {
        var result: [NSView] = []
        var current = superview
        while let view = current {
            result.append(view)
            current = view.superview
        }
        return result
    }
}
#endif
