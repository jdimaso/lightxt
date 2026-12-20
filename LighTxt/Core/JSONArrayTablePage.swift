import Foundation

/// A single projected page. Keys use decoded UTF-8 bytes because two JSON
/// names can be canonically equivalent to Swift while representing distinct
/// sequences of Unicode scalars. Never use a truncated key as an identity.
nonisolated struct JSONArrayTablePage: Sendable {
    static let pageSize = 64
    static let fieldLimit = 64
    static let previewByteLimit = 256

    enum Cell: Sendable, Equatable {
        case value(JSONStructureNode, String, links: [JSONWebLink] = [])
        case missing
        case unknown
        case duplicate
    }

    struct Row: Sendable {
        let node: JSONStructureNode
        let label: String
        let summary: Cell
        fileprivate var cells: [Data: Cell] = [:]
        fileprivate var incomplete = false

        func cell(for field: Data) -> Cell {
            cells[field] ?? (incomplete ? .unknown : .missing)
        }
    }

    let firstOrdinal: Int64
    let nextCursor: JSONStructureChildrenCursor?
    let rows: [Row]
    let fields: [Data]
    let limited: Bool

    /// Object pages are the drill-down view. Their individual members can be
    /// browsed even when the object is wider than the array's field sample.
    init(
        index: JSONStructureIndex,
        parent: JSONStructureNode,
        cursor: JSONStructureChildrenCursor? = nil,
        keeping selected: [Data] = [],
        cancellation: CancellationToken
    ) throws {
        let page = try index.children(
            of: parent, cursor: cursor, limit: Self.pageSize, cancellation: cancellation
        )
        var rows: [Row] = []
        var fields = Array(selected.prefix(Self.fieldLimit))
        var known = Set(fields)
        var limited = false
        for (position, node) in page.nodes.enumerated() {
            if cancellation.isCancelled { throw CancellationError() }
            let preview = try index.preview(for: node, maximumByteCount: Self.previewByteLimit)
            let label = preview.key.map { String(reflecting: $0) + (preview.keyWasTruncated ? "…" : "") }
                ?? "[\(page.firstChildOrdinal + Int64(position))]"
            var row = Row(node: node, label: label, summary: Self.value(node, preview))
            if parent.kind == .array, node.kind == .object {
                let members = try index.children(
                    of: node, limit: Self.fieldLimit, cancellation: cancellation
                )
                row.incomplete = members.nextCursor != nil || !node.isComplete || node.containsErrors
                for member in members.nodes {
                    if cancellation.isCancelled { throw CancellationError() }
                    let item = try index.preview(for: member, maximumByteCount: Self.previewByteLimit)
                    guard let name = item.key, !item.keyWasTruncated else {
                        row.incomplete = true
                        continue
                    }
                    let field = Data(name.utf8)
                    if !known.contains(field) {
                        guard fields.count < Self.fieldLimit else {
                            limited = true
                            continue
                        }
                        fields.append(field)
                        known.insert(field)
                    }
                    row.cells[field] = row.cells[field] == nil ? Self.value(member, item) : .duplicate
                }
                limited = limited || row.incomplete
            }
            rows.append(row)
        }
        self.firstOrdinal = page.firstChildOrdinal
        self.nextCursor = page.nextCursor
        self.rows = rows
        self.fields = fields
        self.limited = limited
    }

    private static func value(_ node: JSONStructureNode, _ preview: JSONStructureNodePreview) -> Cell {
        let text = node.kind == .string ? String(reflecting: preview.value) : preview.value
        let links = preview.webLinks.compactMap { link -> JSONWebLink? in
            guard let visible = link.inQuotedText(preview.value) else { return nil }
            // Reflection escapes quotes, tabs and controls. Map the two ends
            // through the same formatting only if the displayed text grew.
            guard text.utf16.count != preview.value.utf16.count + 2 else { return visible }
            func displayedOffset(_ offset: Int) -> Int {
                let prefix = (preview.value as NSString).substring(to: offset - 1)
                return String(reflecting: prefix).utf16.count - 1
            }
            let start = displayedOffset(visible.range.location)
            let end = displayedOffset(NSMaxRange(visible.range))
            return JSONWebLink(url: link.url, range: NSRange(location: start, length: end - start))
        }
        return .value(node, text + (preview.valueWasTruncated ? "…" : ""), links: links)
    }
}
