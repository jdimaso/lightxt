import AppKit

/// AppKit can send a click in an unselected row to the table before
/// dispatching it to a cell. Let web links handle that first click too.
@MainActor
private final class JSONArrayTableView: NSTableView {
    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let row = row(at: point)
        let column = column(at: point)
        if row >= 0, column >= 0,
           let label = view(atColumn: column, row: row, makeIfNecessary: false) as? JSONLinkLabel,
           label.openLink(for: event) { return }
        super.mouseDown(with: event)
    }
}

/// A read-only sheet for one array. Back navigation retains cursors and the
/// user's field choices, never previous page contents or rendered rows.
@MainActor
final class JSONArrayTablePanel: NSPanel, NSTableViewDataSource, NSTableViewDelegate {
    private struct Frame {
        let parent: JSONStructureNode
        var cursors: [JSONStructureChildrenCursor] = []
        var selection: [Data]?
    }

    private let index: JSONStructureIndex
    private var current: Frame
    private var ancestors: [Frame] = []
    private var page: JSONArrayTablePage?
    private var loading: CancellationToken?
    var sourceUnavailableReason: (() -> String?)?
    private(set) var sourceRange: Range<Int64>?

    private let table = JSONArrayTableView()
    private let back = NSButton(title: "Back", target: nil, action: #selector(goBack))
    private let previous = NSButton(title: "Previous", target: nil, action: #selector(goPrevious))
    private let next = NSButton(title: "Next", target: nil, action: #selector(goNext))
    private let source = NSButton(title: "Show in Source", target: nil, action: #selector(showSource))
    private let fields = NSPopUpButton(frame: .zero, pullsDown: true)
    private let position = NSTextField(labelWithString: "")
    private let hint = NSTextField(labelWithString: "")

    init(index: JSONStructureIndex, array: JSONStructureNode) {
        self.index = index
        current = Frame(parent: array)
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 860, height: 490),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false
        )
        isReleasedWhenClosed = false
        title = "JSON Array"
        minSize = NSSize(width: 640, height: 280)
        configure()
        load()
    }

    private func configure() {
        guard let content = contentView else { return }
        for button in [back, previous, next, source] { button.target = self }
        position.lineBreakMode = .byTruncatingTail
        position.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let controls = NSStackView(views: [back, fields, position, previous, next])
        controls.spacing = 10
        position.setContentHuggingPriority(.defaultLow, for: .horizontal)

        table.usesAlternatingRowBackgroundColors = true
        table.allowsEmptySelection = false
        table.rowHeight = 24
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.delegate = self
        table.dataSource = self
        table.target = self
        table.action = #selector(clickRow)
        table.setAccessibilityLabel("JSON values")
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder
        scroll.documentView = table

        hint.font = .systemFont(ofSize: 12)
        hint.textColor = .secondaryLabelColor
        hint.lineBreakMode = .byTruncatingTail
        hint.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        hint.setContentHuggingPriority(.defaultLow, for: .horizontal)
        source.keyEquivalent = "\r"
        let done = NSButton(title: "Done", target: self, action: #selector(dismiss))
        done.keyEquivalent = "\u{1b}"
        let footer = NSStackView(views: [hint, source, done])
        for view in [controls, scroll, footer] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
            view.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16).isActive = true
            view.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16).isActive = true
        }
        NSLayoutConstraint.activate([
            controls.topAnchor.constraint(equalTo: content.topAnchor, constant: 14),
            scroll.topAnchor.constraint(equalTo: controls.bottomAnchor, constant: 10),
            footer.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: 10),
            footer.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14),
        ])
    }

    private func load() {
        loading?.cancel()
        let token = CancellationToken()
        loading = token
        page = nil
        table.deselectAll(nil)
        table.reloadData()
        position.stringValue = "Loading…"
        hint.stringValue = ""
        back.isEnabled = !ancestors.isEmpty
        previous.isEnabled = !current.cursors.isEmpty
        next.isEnabled = false
        source.isEnabled = false
        fields.isEnabled = false

        let parent = current.parent
        let cursor = current.cursors.last
        let selected = current.selection ?? []
        Task { [weak self, index] in
            let result = await Task.detached(priority: .userInitiated) {
                Result {
                    try JSONArrayTablePage(
                        index: index, parent: parent, cursor: cursor, keeping: selected, cancellation: token
                    )
                }
            }.value
            guard let self, self.loading === token, !token.isCancelled else { return }
            self.loading = nil
            switch result {
            case let .failure(error):
                self.position.stringValue = error.localizedDescription
            case let .success(page):
                self.display(page)
            }
        }
    }

    private func display(_ page: JSONArrayTablePage) {
        self.page = page
        let end = page.firstOrdinal + Int64(page.rows.count)
        let total = current.parent.childCount ?? end
        position.stringValue = page.rows.isEmpty ? "Empty" :
            "\((page.firstOrdinal + 1).formatted())–\(end.formatted()) of \(total.formatted())"
        next.isEnabled = page.nextCursor != nil
        source.isEnabled = !page.rows.isEmpty
        if current.selection == nil, !page.fields.isEmpty {
            current.selection = Array(page.fields.prefix(5))
        }
        hint.stringValue = page.limited
            ? "Up to 64 fields shown. Open an object to browse all its keys."
            : "Click a row to open Source. Click a › value to inspect its children."
        hint.toolTip = hint.stringValue
        rebuildColumns()
        if !page.rows.isEmpty {
            table.scrollRowToVisible(0)
            table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        }
    }

    private func rebuildColumns() {
        guard let page else { return }
        let selected = current.selection ?? []
        fields.removeAllItems()
        fields.addItem(withTitle: "Fields")
        fields.isEnabled = !page.fields.isEmpty
        for field in page.fields {
            let item = NSMenuItem(
                title: String(reflecting: String(decoding: field, as: UTF8.self)),
                action: #selector(toggleField(_:)), keyEquivalent: ""
            )
            item.target = self
            item.representedObject = field
            item.state = selected.contains(field) ? .on : .off
            fields.menu?.addItem(item)
        }
        for column in table.tableColumns { table.removeTableColumn(column) }
        let isArray = current.parent.kind == .array
        let titles = [isArray ? "Index" : "Key", "Value"] +
            selected.map { String(reflecting: String(decoding: $0, as: UTF8.self)) }
        for (number, title) in titles.enumerated() {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(String(number)))
            column.title = title
            column.headerToolTip = title
            column.width = number == 0 && isArray ? 86 : 180
            table.addTableColumn(column)
        }
        table.reloadData()
    }

    @objc private func toggleField(_ sender: NSMenuItem) {
        guard let field = sender.representedObject as? Data else { return }
        var selection = current.selection ?? []
        if let i = selection.firstIndex(of: field) { selection.remove(at: i) }
        else { selection.append(field) }
        current.selection = selection
        rebuildColumns()
    }

    func numberOfRows(in tableView: NSTableView) -> Int { page?.rows.count ?? 0 }

    private func cell(at row: Int, column: Int) -> JSONArrayTablePage.Cell? {
        guard let page, page.rows.indices.contains(row) else { return nil }
        let item = page.rows[row]
        if column == 0 { return .value(item.node, item.label) }
        if column == 1 { return item.summary }
        guard let selected = current.selection, selected.indices.contains(column - 2) else { return nil }
        return item.cell(for: selected[column - 2])
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let tableColumn, let column = Int(tableColumn.identifier.rawValue),
              let cell = cell(at: row, column: column) else { return nil }
        let reuse = NSUserInterfaceItemIdentifier("JSONCell")
        let label = tableView.makeView(withIdentifier: reuse, owner: self) as? JSONLinkLabel
            ?? JSONLinkLabel(labelWithString: "")
        label.identifier = reuse
        label.lineBreakMode = .byTruncatingTail
        label.textColor = .secondaryLabelColor
        var links: [JSONWebLink] = []
        switch cell {
        case .missing: label.stringValue = "— missing"
        case .unknown: label.stringValue = "— not sampled"
        case .duplicate: label.stringValue = "— duplicate key"
        case let .value(node, text, webLinks):
            let expandable = column != 0 && node.kind.isContainer
            label.stringValue = expandable ? "› " + text : text
            label.textColor = expandable ? .linkColor : .labelColor
            links = webLinks
        }
        label.toolTip = label.stringValue
        label.setWebLinks(links)
        return label
    }

    @objc private func clickRow() {
        let column = table.clickedColumn
        guard table.tableColumns.indices.contains(column),
              let id = Int(table.tableColumns[column].identifier.rawValue),
              let clicked = cell(at: table.clickedRow, column: id) else { return }
        if id != 0, case let .value(node, _, _) = clicked, node.kind.isContainer {
            ancestors.append(current)
            current = Frame(parent: node)
            load()
        } else {
            revealSource(at: table.clickedRow)
        }
    }

    @objc private func showSource() {
        revealSource(at: table.selectedRow)
    }

    private func revealSource(at row: Int) {
        guard let page, page.rows.indices.contains(row) else { return }
        if let reason = sourceUnavailableReason?() {
            hint.stringValue = reason
            hint.toolTip = reason
            return
        }
        sourceRange = page.rows[row].node.byteRange
        dismiss()
    }

    @objc private func goNext() {
        guard let cursor = page?.nextCursor else { return }
        current.cursors.append(cursor)
        load()
    }

    @objc private func goPrevious() {
        guard current.cursors.popLast() != nil else { return }
        load()
    }

    @objc private func goBack() {
        guard let parent = ancestors.popLast() else { return }
        current = parent
        load()
    }

    @objc func dismiss() {
        loading?.cancel()
        sheetParent?.endSheet(self)
    }
}
