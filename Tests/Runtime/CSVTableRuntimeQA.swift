#if LIGHTXT_STANDALONE_CSV_QA
import AppKit
import Foundation

enum SyntaxFileType { case csv }
struct EditorLineLocation: Sendable {
    let lineNumber: Int64
    let lineStartByteOffset: Int64
}
struct SyntaxFoldRange: Sendable {}

// Keep this standalone harness independent of the app's syntax/session layer.
// CSVTableView only needs delimiter presentation plus conservative document
// access checks; the real mutation delegate below remains authoritative.
enum DelimitedTextDelimiter: UInt8, CaseIterable {
    case comma = 0x2C
    case tab = 0x09
    case semicolon = 0x3B
    case pipe = 0x7C

    var displayName: String {
        switch self {
        case .comma: "Comma"
        case .tab: "Tab"
        case .semicolon: "Semicolon"
        case .pipe: "Pipe"
        }
    }
}

@MainActor
protocol LighTxtDocumentSession: AnyObject {
    var isReadOnly: Bool { get }
    var isSourceTextValidated: Bool { get }
    var originalSourceURL: URL? { get }
    func setDelimitedTextDelimiter(_ delimiter: DelimitedTextDelimiter)
}

@MainActor
protocol VirtualTextEditorDelegate: AnyObject {
    var editorDocumentByteCount: Int64 { get }
    var editorSyntaxFileType: SyntaxFileType { get }
    func editorSnapshot() throws -> DocumentSnapshot
    func editorReadBytes(in range: Range<Int64>) throws -> Data
    func editorReplaceBytes(in range: Range<Int64>, with bytes: Data) throws
    func editorLineLocation(at byteOffset: Int64) -> EditorLineLocation
    func editorDidCommitEdit(replaced range: Range<Int64>, insertedByteCount: Int64)
    func editorSelectionDidChange(byteRange: Range<Int64>, line: Int64, column: Int)
    func editorDidLoadViewport(byteRange: Range<Int64>)
    func editorDidExpose(byteRange: Range<Int64>)
    func editorDidDiscoverStructure(
        folds: [SyntaxFoldRange],
        viewportData: Data,
        viewportBaseOffset: Int64
    )
    func editorDidFail(_ error: Error)
}

@MainActor
protocol CSVMutationEditorDelegate: VirtualTextEditorDelegate {
    func editorApplyCSVRowEdits(
        _ edits: [ByteEdit],
        replacing snapshot: DocumentSnapshot,
        completion: @escaping (Result<Void, Error>) -> Void
    )
    func editorApplyCSVColumnMutation(
        _ mutation: CSVColumnMutation,
        snapshot: DocumentSnapshot,
        index: CSVRowIndex,
        progress: @escaping (CSVColumnRewriteProgress) -> Void,
        completion: @escaping (Result<CSVColumnRewriteResult, Error>) -> Void
    )
    func editorCancelCSVMutation()
}

@main
@MainActor
struct CSVTableRuntimeQA {
    static func main() throws {
        guard CommandLine.arguments.count >= 3 else { throw QAError.usage }
        _ = NSApplication.shared
        let fixtureURL = URL(fileURLWithPath: CommandLine.arguments[1])
        let outputDirectory = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
        try FileManager.default.createDirectory(
            at: outputDirectory,
            withIntermediateDirectories: true
        )

        let fixtureDelegate = try QACSVDelegate(url: fixtureURL)
        let fixtureView = CSVTableView(frame: NSRect(x: 0, y: 0, width: 1_000, height: 720))
        let fixtureWindow = makeWindow(containing: fixtureView, appearance: .aqua)
        fixtureWindow.makeKeyAndOrderFront(nil)
        var fixtureComplete = false
        fixtureView.onStatusChange = { _, busy in fixtureComplete = !busy }
        fixtureView.editorDelegate = fixtureDelegate
        try wait(until: { fixtureComplete }, timeout: 5, failure: "Small CSV fixture did not finish indexing")
        guard let fixtureTable = descendant(of: fixtureView, as: NSTableView.self),
              fixtureTable.numberOfRows == 4,
              fixtureTable.numberOfColumns == 5 else {
            throw QAError.failed("CSV table did not detect a four-row/four-column fixture with fixed header")
        }
        guard let fixtureScrollView = fixtureTable.enclosingScrollView else {
            throw QAError.failed("CSV table was not hosted by its production scroll view")
        }
        guard fixtureView.qaLoadInMemoryButtonTitle == "Load CSV in Memory",
              fixtureView.qaLoadInMemoryIsEnabled,
              fixtureView.qaLoadInMemoryHelpText.contains("very fast queries"),
              fixtureView.qaLoadInMemoryHelpText.contains("consume a lot of memory") else {
            throw QAError.failed("CSV View did not expose the opt-in memory accelerator and warning")
        }
        var requestedMemoryConfiguration: (DelimitedTextDelimiter, Bool, [String])?
        fixtureView.onLoadInMemoryRequest = { delimiter, firstRowIsHeader, names in
            requestedMemoryConfiguration = (delimiter, firstRowIsHeader, names)
        }
        fixtureView.qaRequestLoadInMemory()
        try wait(until: { requestedMemoryConfiguration != nil }, timeout: 5, failure: "Missing CSV import request")
        guard requestedMemoryConfiguration?.0 == .comma,
              requestedMemoryConfiguration?.1 == true,
              requestedMemoryConfiguration?.2.count == 4 else {
            throw QAError.failed("CSV View did not forward its current delimiter, header, and columns")
        }
        fixtureView.layoutSubtreeIfNeeded()
        fixtureTable.headerView?.layoutSubtreeIfNeeded()
        try assertComfortScrollers(fixtureScrollView, label: "CSV table")
        try checkTablePreferences(in: outputDirectory)
        try checkExportAndProjectionIntegrity(in: outputDirectory)
        try checkCellAnalysis(in: outputDirectory)
        fixtureWindow.makeKeyAndOrderFront(nil)

        try assertHeaderLayout(fixtureView, column: 0, label: "initial 1000pt fixture")

        // Inspecting a multiline value must not enter the field editor or
        // disturb the user's selection when Escape closes the inspector.
        guard fixtureView.jumpToDisplayedRow(3) == nil,
              fixtureView.qaInspectValue(row: 2, column: 2),
              fixtureView.qaInspectorText == "multiline\ncell",
              fixtureView.qaInspectorContext == "Source row 4 · Read-only",
              fixtureView.qaInspectorIsReadable else {
            throw QAError.failed("CSV multiline inspector lost wrapping, source context, or read-only behavior")
        }
        fixtureView.qaCloseInspector()
        guard !fixtureView.qaInspectorIsVisible, fixtureView.qaSelectedDisplayedRow == 2,
              fixtureView.jumpToDisplayedRow(0) != nil,
              fixtureView.qaSelectedDisplayedRow == 2 else {
            throw QAError.failed("CSV inspector dismissal or invalid row navigation changed selection")
        }

        let longValueURL = outputDirectory.appendingPathComponent("inspector-values.csv")
        let completeLongValue = String(repeating: "x", count: 96_000) + "\nlast line"
        let boundedLongValue = String(repeating: "y", count: 300_000)
        try Data("id,note\n1,\"\(completeLongValue)\"\n2,\(boundedLongValue)\n".utf8).write(to: longValueURL)
        let longDelegate = try QACSVDelegate(url: longValueURL)
        let longView = CSVTableView(frame: NSRect(x: 0, y: 0, width: 900, height: 500))
        let longWindow = makeWindow(containing: longView, appearance: .aqua)
        longWindow.makeKeyAndOrderFront(nil)
        longView.editorDelegate = longDelegate
        try wait(until: { longView.qaInspectValue(row: 0, column: 1) }, timeout: 5,
                 failure: "Long CSV value never became inspectable")
        try wait(until: { longView.qaInspectorText == completeLongValue }, timeout: 5,
                 failure: "CSV inspector did not fetch beyond its 64 KiB table preview")
        guard longView.qaInspectorNotice?.contains("Complete value") == true else {
            throw QAError.failed("Complete CSV inspector value was incorrectly labelled as partial")
        }
        guard longView.qaInspectValue(row: 1, column: 1) else {
            throw QAError.failed("Oversized CSV value was not inspectable")
        }
        try wait(until: { longView.qaInspectorNotice?.contains("not the complete value") == true }, timeout: 5,
                 failure: "CSV inspector did not disclose its bounded preview")
        guard longView.qaInspectorText?.utf8.count == 256 << 10 else {
            throw QAError.failed("CSV inspector exceeded or failed to reach its 256 KiB preview bound")
        }
        longView.deactivate()
        guard !longView.qaInspectorIsVisible else {
            throw QAError.failed("Leaving CSV table mode retained a stale inspector")
        }
        longWindow.close()
        fixtureWindow.makeKeyAndOrderFront(nil)

        let fixtureSnapshot = try fixtureDelegate.editorSnapshot()
        let fixtureBytes = try fixtureSnapshot.data(in: 0..<fixtureSnapshot.byteCount)
        let trueNeedle = Data("true".utf8)
        var trueRanges: [Range<Int64>] = []
        var searchCursor = fixtureBytes.startIndex
        while searchCursor < fixtureBytes.endIndex,
              let found = fixtureBytes.range(
                  of: trueNeedle,
                  in: searchCursor..<fixtureBytes.endIndex
              ) {
            trueRanges.append(Int64(found.lowerBound)..<Int64(found.upperBound))
            searchCursor = found.upperBound
        }
        guard trueRanges.count == 3 else {
            throw QAError.failed("CSV search-highlight fixture did not contain three true values")
        }
        let navigation = try fixtureView.qaResolveSearchNavigation(trueRanges)
        guard navigation.sourceRecordsByRange[trueRanges[0]] == 1,
              navigation.sourceRecordsByRange[trueRanges[1]] == 2,
              navigation.sourceRecordsByRange[trueRanges[2]] == 4 else {
            throw QAError.failed("CSV match bytes did not resolve to their physical source rows")
        }
        fixtureView.qaRevealSearchMatch(trueRanges[2])
        guard fixtureView.qaSelectedDisplayedRow == 3 else {
            throw QAError.failed("CSV Find did not jump to the first requested matching row")
        }
        fixtureView.qaUpdateSearchMatches(trueRanges)
        try wait(
            until: {
                [0, 1, 2, 3].allSatisfy {
                    fixtureView.qaSearchHighlight(displayedRow: $0, dataColumn: 3) != nil
                }
            },
            timeout: 2,
            failure: "CSV search-highlight cells did not materialize"
        )
        guard fixtureView.qaSearchHighlight(displayedRow: 0, dataColumn: 3) == "match",
              fixtureView.qaSearchHighlight(displayedRow: 1, dataColumn: 3) == "match",
              fixtureView.qaSearchHighlight(displayedRow: 2, dataColumn: 3) == "none",
              fixtureView.qaSearchHighlight(displayedRow: 3, dataColumn: 3) == "match" else {
            throw QAError.failed("CSV Find did not highlight every matching visible cell")
        }
        fixtureView.qaUpdateSearchMatches(trueRanges, focusedRange: trueRanges[1])
        guard fixtureView.qaSearchHighlight(displayedRow: 0, dataColumn: 3) == "match",
              fixtureView.qaSearchHighlight(displayedRow: 1, dataColumn: 3) == "focused",
              fixtureView.qaSearchHighlight(displayedRow: 3, dataColumn: 3) == "match" else {
            throw QAError.failed("CSV Find did not distinguish the focused match")
        }
        fixtureView.clearSearchMatches()
        guard [0, 1, 2, 3].allSatisfy({
            fixtureView.qaSearchHighlight(displayedRow: $0, dataColumn: 3) == "none"
        }) else {
            throw QAError.failed("Clearing CSV Find left a recycled cell highlighted")
        }

        let parquetExportURL = outputDirectory.appendingPathComponent("runtime-qa-export.parquet")
        fixtureView.qaExportCurrentView(to: parquetExportURL, format: .parquet)
        try wait(
            until: { !fixtureView.isExporting },
            timeout: 15,
            failure: "CSV View did not finish its Parquet export"
        )
        guard fixtureDelegate.lastError == nil,
              let parquetData = try? Data(contentsOf: parquetExportURL),
              parquetData.count >= 12,
              parquetData.prefix(4) == Data("PAR1".utf8),
              parquetData.suffix(4) == Data("PAR1".utf8) else {
            throw QAError.failed(
                "CSV View did not publish a valid Parquet envelope: "
                    + (fixtureDelegate.lastError?.localizedDescription ?? "missing output")
            )
        }

        // Exercise the exact production hosting path which regressed: a real
        // titled/resizable window lets NSScrollView take ownership of the
        // table header, tile it, and tile it again during resize. Verify the
        // rendered title glyph and the native Contains label—not merely the
        // ideal cell rectangles—occupy separate, fully visible rows.
        let headerDelegate = try QACSVDelegate(url: fixtureURL)
        let headerView = CSVTableView(frame: NSRect(x: 0, y: 0, width: 1_400, height: 900))
        let headerWindow = makeWindow(
            containing: headerView,
            appearance: .aqua,
            styleMask: [.titled, .closable, .resizable]
        )
        var headerReady = false
        headerView.onStatusChange = { _, busy in headerReady = !busy }
        headerView.editorDelegate = headerDelegate
        try wait(until: { headerReady }, timeout: 5, failure: "Header-layout fixture did not index")
        try settleLayout(window: headerWindow, view: headerView)
        for column in 0..<4 {
            try assertHeaderLayout(headerView, column: column, label: "1400pt light column \(column)")
        }
        try assertNoHorizontalFilterRule(
            headerView,
            column: 3,
            label: "1400pt inactive light"
        )
        try render(
            headerView,
            to: outputDirectory.appendingPathComponent("csv-header-1400-light.png")
        )

        headerWindow.appearance = NSAppearance(named: .darkAqua)
        try settleLayout(window: headerWindow, view: headerView)
        guard let grid = descendant(of: headerView, as: CSVRangeTableView.self) else {
            throw QAError.failed("Missing dark table")
        }
        for index in 0...1 {
            let expected = index == 0 ? LighTxtTheme.editorBackground : LighTxtTheme.gutterBackground
            guard let row = grid.rowView(atRow: index, makeIfNecessary: true),
                  LighTxtTheme.resolved(row.backgroundColor, for: row.effectiveAppearance)
                    == LighTxtTheme.resolved(expected, for: row.effectiveAppearance) else {
                throw QAError.failed("The dark table retained a light row or ignored theme stripes")
            }
        }
        for column in 0..<4 {
            try assertHeaderLayout(headerView, column: column, label: "1400pt dark column \(column)")
        }
        try assertNoHorizontalFilterRule(
            headerView,
            column: 3,
            label: "1400pt inactive dark"
        )
        try render(
            headerView,
            to: outputDirectory.appendingPathComponent("csv-header-1400-dark.png")
        )

        // Make the source columns wider than the narrow viewport, resize and
        // reorder them, then use an actual horizontal scroll. Geometry must
        // continue to be resolved by stable source-column identifiers.
        for (column, width) in [CGFloat(300), 360, 320, 340].enumerated() {
            headerView.qaResizeDataColumn(column, width: width)
        }
        headerView.qaMoveDataColumn(3, toVisualIndex: 1)
        headerWindow.setContentSize(NSSize(width: 1_000, height: 720))
        headerView.frame = NSRect(x: 0, y: 0, width: 1_000, height: 720)
        try settleLayout(window: headerWindow, view: headerView)
        headerView.qaScrollDataColumnToVisible(2)
        try settleLayout(window: headerWindow, view: headerView)
        try wait(
            until: { headerView.qaAccessibleFilterButtonColumns.contains(2) },
            timeout: 2,
            failure: "Scrolled dark header column did not materialize its filter controls; "
                + "offset=\(headerView.qaHorizontalOffset), "
                + "controls=\(headerView.qaAccessibleFilterButtonColumns.sorted())"
        )
        try assertHeaderLayout(headerView, column: 2, label: "1000pt reordered/scrolled dark")
        try assertNoHorizontalFilterRule(
            headerView,
            column: 2,
            label: "1000pt reordered/scrolled inactive dark"
        )
        try render(
            headerView,
            to: outputDirectory.appendingPathComponent("csv-header-1000-dark.png")
        )

        headerWindow.appearance = NSAppearance(named: .aqua)
        headerView.qaScrollDataColumnToVisible(3)
        try settleLayout(window: headerWindow, view: headerView)
        try wait(
            until: { headerView.qaAccessibleFilterButtonColumns.contains(3) },
            timeout: 2,
            failure: "Scrolled light header column did not materialize its filter controls"
        )
        try assertHeaderLayout(headerView, column: 3, label: "1000pt reordered/scrolled light")
        try assertNoHorizontalFilterRule(
            headerView,
            column: 3,
            label: "1000pt reordered/scrolled inactive light"
        )
        try render(
            headerView,
            to: outputDirectory.appendingPathComponent("csv-header-1000-light.png")
        )

        // The overlay owns active fill as well as its ordinary border. Keep a
        // real filter active while capturing both sort directions so the band
        // mask cannot regress active state or native sorting chrome.
        guard let headerTable = descendant(of: headerView, as: NSTableView.self) else {
            throw QAError.failed("Active header-line fixture table was unavailable")
        }
        headerReady = false
        headerView.qaApplyContainsFilter(column: 3, value: "true")
        try wait(
            until: { headerReady && headerTable.numberOfRows == 3 },
            timeout: 5,
            failure: "Active header-line filter did not finish"
        )
        headerReady = false
        headerView.qaCycleHeaderSort(column: 0)
        try wait(until: { headerReady }, timeout: 5, failure: "Active ascending header sort did not finish")
        guard let idVisualColumn = headerTable.tableColumns.firstIndex(where: {
            $0.identifier.rawValue == "csv-column-0"
        }),
              try cellValues(in: headerTable, column: idVisualColumn, rows: 0..<3)
                == ["1", "2", "4"] else {
            throw QAError.failed("Active ascending header sort did not preserve source-column targeting")
        }
        headerView.qaScrollDataColumnToVisible(3)
        try settleLayout(window: headerWindow, view: headerView)
        try assertHeaderLayout(headerView, column: 3, label: "active ascending light")
        try assertNoHorizontalFilterRule(
            headerView,
            column: 3,
            label: "active ascending light",
            captureURL: outputDirectory.appendingPathComponent(
                "csv-header-closeup-active-ascending-light.png"
            )
        )

        headerReady = false
        headerView.qaCycleHeaderSort(column: 0)
        try wait(until: { headerReady }, timeout: 5, failure: "Active descending header sort did not finish")
        guard try cellValues(in: headerTable, column: idVisualColumn, rows: 0..<3)
                == ["4", "2", "1"] else {
            throw QAError.failed("Active descending header sort did not preserve source-column targeting")
        }
        _ = try headerView.qaResolveSearchNavigation(trueRanges)
        headerView.qaRevealSearchMatch(trueRanges[0])
        guard headerView.qaSelectedDisplayedRow == 2 else {
            throw QAError.failed("CSV Find did not reverse-map a source match through descending sort")
        }
        headerView.qaRevealSearchMatch(trueRanges[2])
        guard headerView.qaSelectedDisplayedRow == 0 else {
            throw QAError.failed("Clicking a later Find Result did not jump to its sorted table row")
        }
        headerView.qaScrollDataColumnToVisible(3)
        try settleLayout(window: headerWindow, view: headerView)
        try assertHeaderLayout(headerView, column: 3, label: "active descending light")
        try assertNoHorizontalFilterRule(
            headerView,
            column: 3,
            label: "active descending light",
            captureURL: outputDirectory.appendingPathComponent(
                "csv-header-closeup-active-descending-light.png"
            )
        )

        headerWindow.appearance = NSAppearance(named: .darkAqua)
        try settleLayout(window: headerWindow, view: headerView)
        try assertHeaderLayout(headerView, column: 3, label: "active descending dark")
        try assertNoHorizontalFilterRule(
            headerView,
            column: 3,
            label: "active descending dark",
            captureURL: outputDirectory.appendingPathComponent(
                "csv-header-closeup-active-descending-dark.png"
            )
        )

        let retileCountAfterResize = headerView.qaHeaderRetileCount
        try settleLayout(window: headerWindow, view: headerView)
        guard headerView.qaHeaderRetileCount == retileCountAfterResize else {
            throw QAError.failed("CSV header-height enforcement did not settle after window retile")
        }
        headerWindow.orderOut(nil)

        let accessibilityLabels = descendants(of: fixtureView, as: NSButton.self)
            .compactMap { $0.accessibilityLabel() }
        guard !accessibilityLabels.contains("Add CSV row or column"),
              !accessibilityLabels.contains("Delete CSV row or column"),
              fixtureView.qaAccessibleFilterButtonColumns.count >= 4 else {
            throw QAError.failed("CSV filter buttons are not accessible, or removed global Add/Delete controls remain")
        }
        guard fixtureView.qaRowContextMenuTitles(row: 0) == [
            "Inspect Value…", "Add Row Above", "Add Row Below", "Delete Row",
        ] else {
            throw QAError.failed("Row mutations did not move to the table body context menu")
        }

        let pristineFixture = try documentString(fixtureDelegate.engine)

        // The header's contains editor owns a draft. Human-paced typing must
        // neither install a filter nor surrender focus; Escape restores the
        // committed value without touching the document or row projection.
        fixtureView.qaBeginInlineContainsFilter(column: 1)
        fixtureView.qaTypeInlineContainsFilter("G")
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.22))
        fixtureView.qaTypeInlineContainsFilter("Grace")
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.35))
        guard fixtureView.qaCommittedFilter(column: 1) == nil,
              fixtureTable.numberOfRows == 4,
              fixtureView.qaInlineFilterHasFocus else {
            throw QAError.failed("Inline contains typing applied early or lost focus")
        }
        fixtureView.qaCancelInlineContainsFilter()
        guard fixtureView.qaCommittedFilter(column: 1) == nil,
              fixtureTable.numberOfRows == 4 else {
            throw QAError.failed("Escape committed an inline contains draft")
        }

        // The unique-values picker keeps its search field alive while typing.
        // It commits text only on Return/focus loss and exact checkboxes as OR.
        fixtureView.qaShowFilterPopover(column: 1)
        try wait(
            until: { fixtureView.qaPopoverUniqueValues.count == 4 },
            timeout: 5,
            failure: "Unique-value picker did not discover the complete name column"
        )
        fixtureView.qaTypePopoverContains("A")
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.22))
        fixtureView.qaTypePopoverContains("Ad")
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.35))
        guard fixtureView.qaCommittedFilter(column: 1) == nil,
              fixtureTable.numberOfRows == 4,
              fixtureView.qaPopoverFilterHasFocus else {
            throw QAError.failed(
                "Popover typing state: committed=\(String(describing: fixtureView.qaCommittedFilter(column: 1))), rows=\(fixtureTable.numberOfRows), focus=\(fixtureView.qaPopoverFilterHasFocus)"
            )
        }
        fixtureComplete = false
        fixtureView.qaCommitPopoverContains()
        try wait(
            until: { fixtureComplete && fixtureTable.numberOfRows == 1 },
            timeout: 5,
            failure: "Committed full contains query did not finish"
        )
        guard fixtureView.qaCommittedFilter(column: 1)?.contains == "Ad",
              fixtureView.qaPopoverFilterHasFocus,
              fixtureView.qaFilterChipCount == 1 else {
            throw QAError.failed("Query launch stole filter focus or active chip did not reflect the full query")
        }
        fixtureComplete = false
        fixtureView.qaClearFilterChip(column: 1)
        try wait(
            until: { fixtureComplete && fixtureTable.numberOfRows == 4 },
            timeout: 5,
            failure: "Clearing the typed filter chip did not restore rows"
        )

        // Clicking to another control follows AppKit's end-editing delegate
        // path. The complete draft must commit once—not once per keystroke and
        // not again when the field editor resigns.
        fixtureView.qaShowFilterPopover(column: 1)
        try wait(
            until: { fixtureView.qaPopoverUniqueValues.count == 4 },
            timeout: 5,
            failure: "Focus-loss picker did not load unique values"
        )
        fixtureView.qaTypePopoverContains("Grace")
        let queriesBeforeFocusLoss = fixtureView.qaQueryLaunchCount
        fixtureComplete = false
        fixtureView.qaEndPopoverContainsEditingByFocusLoss()
        try wait(
            until: { fixtureComplete && fixtureTable.numberOfRows == 1 },
            timeout: 5,
            failure: "Focus loss did not commit the full contains query"
        )
        guard fixtureView.qaCommittedFilter(column: 1)?.contains == "Grace",
              fixtureView.qaQueryLaunchCount == queriesBeforeFocusLoss + 1 else {
            throw QAError.failed("Focus loss committed more than one filter query")
        }
        fixtureComplete = false
        fixtureView.qaClearFilterChip(column: 1)
        try wait(
            until: { fixtureComplete && fixtureTable.numberOfRows == 4 },
            timeout: 5,
            failure: "Clearing the focus-loss filter did not restore rows"
        )

        fixtureView.qaShowFilterPopover(column: 3)
        try wait(
            until: { Set(fixtureView.qaPopoverUniqueValues) == ["false", "true"] },
            timeout: 5,
            failure: "Boolean unique values were not shown"
        )
        fixtureComplete = false
        fixtureView.qaTogglePopoverValue("true")
        try wait(
            until: { fixtureComplete && fixtureTable.numberOfRows == 3 },
            timeout: 5,
            failure: "Exact checkbox selection did not filter rows"
        )
        guard fixtureView.qaPopoverFilterHasFocus,
              fixtureView.qaCommittedFilter(column: 3)?.selected == ["true"] else {
            throw QAError.failed("Checkbox query closed the picker, stole focus, or lost its exact value")
        }
        fixtureComplete = false
        fixtureView.qaTogglePopoverValue("false")
        try wait(
            until: { fixtureComplete && fixtureTable.numberOfRows == 4 },
            timeout: 5,
            failure: "Multi-select values were not ORed within one column"
        )
        guard fixtureView.qaCommittedFilter(column: 3)?.selected == ["false", "true"],
              fixtureView.qaFilterChipCount == 1 else {
            throw QAError.failed("Filter chip lost the multi-select state")
        }

        // Replacing a filter popover with Summary must cancel discovery; the
        // chip then reopens the same logical source column. Reorder first to
        // prove visual position never changes its target.
        fixtureView.qaShowColumnSummary(column: 3)
        fixtureView.qaMoveDataColumn(3, toVisualIndex: 1)
        fixtureView.qaOpenFilterChip(column: 3)
        try wait(
            until: { Set(fixtureView.qaPopoverUniqueValues) == ["false", "true"] },
            timeout: 5,
            failure: "Chip did not reopen its source column after reorder"
        )
        fixtureView.qaTypePopoverContains("t")
        fixtureComplete = false
        fixtureView.qaCommitPopoverContains()
        try wait(
            until: { fixtureComplete && fixtureTable.numberOfRows == 3 },
            timeout: 5,
            failure: "Commit from a chip-anchored popover did not finish"
        )
        guard fixtureView.qaHasPresentedPopover,
              fixtureView.qaPopoverAnchoredToFilterChip,
              fixtureView.qaPopoverFilterHasFocus else {
            throw QAError.failed("Chip rebuild detached its open filter popover")
        }
        fixtureComplete = false
        fixtureView.qaTogglePopoverValue("false")
        try wait(
            until: { fixtureComplete && fixtureTable.numberOfRows == 3 },
            timeout: 5,
            failure: "Checkbox commit from the rebuilt chip popover did not finish"
        )
        guard fixtureView.qaHasPresentedPopover,
              fixtureView.qaPopoverAnchoredToFilterChip,
              fixtureView.qaPopoverFilterHasFocus else {
            throw QAError.failed("Checkbox commit detached the chip-anchored popover")
        }
        fixtureComplete = false
        fixtureView.qaClearFilterChip(column: 3)
        try wait(
            until: { fixtureComplete && fixtureTable.numberOfRows == 4 },
            timeout: 5,
            failure: "Clearing reordered-column chip did not restore rows"
        )
        fixtureView.qaMoveDataColumn(3, toVisualIndex: 4)
        guard try documentString(fixtureDelegate.engine) == pristineFixture else {
            throw QAError.failed("Filter UI interactions mutated CSV document bytes")
        }

        // Drive the real header delegate cycle: ascending, descending, then
        // back to source order. The third click is LighTxt's native three-state
        // behavior layered over NSTableView's two-state descriptor toggle.
        fixtureComplete = false
        fixtureView.qaCycleHeaderSort(column: 0)
        try wait(until: { fixtureComplete }, timeout: 5, failure: "Ascending header sort did not finish")
        guard try cellValues(in: fixtureTable, column: 1, rows: 0..<4) == ["1", "2", "3", "4"] else {
            throw QAError.failed("Ascending header sort returned the wrong row order")
        }
        fixtureComplete = false
        fixtureView.qaCycleHeaderSort(column: 0)
        try wait(until: { fixtureComplete }, timeout: 5, failure: "Descending header sort did not finish")
        guard try cellValues(in: fixtureTable, column: 1, rows: 0..<4) == ["4", "3", "2", "1"] else {
            throw QAError.failed("Descending header sort returned the wrong row order")
        }
        fixtureComplete = false
        fixtureView.qaCycleHeaderSort(column: 0)
        try wait(until: { fixtureComplete }, timeout: 5, failure: "Clearing header sort did not finish")
        guard try cellValues(in: fixtureTable, column: 1, rows: 0..<4) == ["1", "2", "3", "4"] else {
            throw QAError.failed("Third header click did not restore source row order")
        }

        fixtureComplete = false
        fixtureView.qaApplyContainsFilter(column: 3, value: "true")
        try wait(until: { fixtureComplete }, timeout: 5, failure: "Column filter did not finish")
        guard fixtureTable.numberOfRows == 3,
              try cellValues(in: fixtureTable, column: 2, rows: 0..<3) == ["Ada", "Grace", "Zoë"] else {
            throw QAError.failed("Column filter did not map displayed rows to matching source records")
        }
        fixtureComplete = false
        fixtureView.qaClearFilters()
        try wait(until: { fixtureComplete }, timeout: 5, failure: "Clearing the column filter did not finish")
        guard fixtureTable.numberOfRows == 4 else {
            throw QAError.failed("Clearing filters did not restore every source row")
        }

        var fixtureSummary: Result<String, Error>?
        fixtureView.qaRequestColumnSummary(column: 3) { fixtureSummary = $0 }
        try wait(until: { fixtureSummary != nil }, timeout: 5, failure: "Column Summary did not finish")
        let summaryText = try fixtureSummary!.get()
        guard summaryText.contains("Complete dataset"),
              summaryText.contains("Rows=4"),
              summaryText.contains("true:3") else {
            throw QAError.failed("Column Summary did not report complete sampling and top values: \(summaryText)")
        }

        // Capture the requested UX in a meaningful state: a contains draft
        // and an exact-value selection are both active, their chip is visible,
        // and the unique-value picker remains open.
        fixtureView.qaShowFilterPopover(column: 1)
        try wait(
            until: { fixtureView.qaPopoverUniqueValues.count == 4 },
            timeout: 5,
            failure: "Capture picker did not load unique values"
        )
        fixtureView.qaTypePopoverContains("a")
        fixtureComplete = false
        fixtureView.qaCommitPopoverContains()
        try wait(
            until: { fixtureComplete && fixtureTable.numberOfRows == 2 },
            timeout: 5,
            failure: "Capture contains filter did not finish"
        )
        fixtureComplete = false
        fixtureView.qaTogglePopoverValue("Ada")
        try wait(
            until: { fixtureComplete && fixtureTable.numberOfRows == 1 },
            timeout: 5,
            failure: "Capture exact-value filter did not finish"
        )
        guard fixtureView.qaFilterChipCount == 1,
              fixtureView.qaHasPresentedPopover,
              let capturePopover = fixtureView.qaPopoverContentView else {
            throw QAError.failed("Active filter capture did not retain its chip and picker")
        }

        fixtureWindow.appearance = NSAppearance(named: .aqua)
        capturePopover.appearance = fixtureWindow.appearance
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
        fixtureView.qaPreparePopoverCaptureBackground()
        fixtureView.layoutSubtreeIfNeeded()
        try render(
            fixtureView,
            overlay: capturePopover,
            to: outputDirectory.appendingPathComponent("csv-light.png")
        )
        fixtureWindow.appearance = NSAppearance(named: .darkAqua)
        capturePopover.appearance = fixtureWindow.appearance
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
        fixtureView.qaPreparePopoverCaptureBackground()
        fixtureView.layoutSubtreeIfNeeded()
        guard fixtureView.qaFilterAffordanceContrast >= 3 else {
            throw QAError.failed("Dark CSV filter magnifier/funnel contrast fell below 3:1")
        }
        try render(
            fixtureView,
            overlay: capturePopover,
            to: outputDirectory.appendingPathComponent("csv-dark.png")
        )

        // Mutations use a private fixture copy and the same delegate contract
        // as the document session. Every operation must publish one undoable
        // byte result and survive a controller-style CSV reload.
        let mutationURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "LighTxt-CSV-mutation-QA-\(UUID().uuidString).csv"
        )
        try FileManager.default.copyItem(at: fixtureURL, to: mutationURL)
        defer { try? FileManager.default.removeItem(at: mutationURL) }
        let mutationDelegate = try QACSVDelegate(url: mutationURL)
        let mutationView = CSVTableView(frame: NSRect(x: 0, y: 0, width: 900, height: 620))
        let mutationWindow = makeWindow(containing: mutationView, appearance: .aqua)
        _ = mutationWindow
        var mutationReady = false
        mutationView.onStatusChange = { _, busy in mutationReady = !busy }
        mutationDelegate.onDocumentChange = { [weak mutationView] in
            mutationView?.reloadDocument()
        }
        mutationView.editorDelegate = mutationDelegate
        try wait(until: { mutationReady }, timeout: 5, failure: "Mutation fixture did not index")
        let baseline = try documentString(mutationDelegate.engine)
        guard let mutationTable = descendant(of: mutationView, as: NSTableView.self) else {
            throw QAError.failed("Mutation fixture table was not available")
        }

        // A structural rewrite owns column coordinates until publication.
        // Filter affordances must reject drafts during that interval, then
        // resume against the freshly indexed schema.
        mutationDelegate.deferColumnMutations = true
        mutationReady = false
        mutationView.qaAddColumn(at: 1, name: "delayed")
        try wait(
            until: { mutationView.qaStructuralMutationInFlight },
            timeout: 2,
            failure: "Delayed column mutation never entered its guarded phase"
        )
        mutationView.qaShowFilterPopover(column: 1)
        mutationView.qaBeginInlineContainsFilter(column: 1)
        guard !mutationView.qaHasPresentedPopover,
              !mutationView.qaInlineFilterHasFocus,
              mutationView.qaCommittedFilter(column: 1) == nil else {
            throw QAError.failed("Filter committed stale coordinates during a structural mutation")
        }
        mutationDelegate.deferColumnMutations = false
        mutationDelegate.completeDeferredColumnMutation()
        try wait(
            until: { mutationReady && mutationView.qaColumnTitles.contains("delayed") },
            timeout: 5,
            failure: "Delayed column mutation did not publish and reindex"
        )
        guard mutationDelegate.engine.undo(), try documentString(mutationDelegate.engine) == baseline else {
            throw QAError.failed("Could not restore baseline after delayed-mutation filter guard")
        }
        mutationReady = false
        mutationView.reloadDocument()
        try wait(until: { mutationReady }, timeout: 5, failure: "Delayed mutation undo did not reindex")

        // Editing a projected key must discard the pre-edit row map and run a
        // generation-safe replacement query. Membership and order both need
        // to reflect the durable cell value, without switching to text mode.
        mutationReady = false
        mutationView.qaApplyContainsFilter(column: 3, value: "true")
        try wait(until: { mutationReady }, timeout: 5, failure: "Edit regression filter did not finish")
        guard let filteredKeyCell = mutationTable.view(
            atColumn: 4,
            row: 0,
            makeIfNecessary: true
        ) as? NSTextField else {
            throw QAError.failed("Filtered key cell was unavailable")
        }
        mutationView.controlTextDidBeginEditing(Notification(
            name: NSControl.textDidBeginEditingNotification,
            object: filteredKeyCell
        ))
        filteredKeyCell.stringValue = "false"
        mutationView.controlTextDidEndEditing(Notification(
            name: NSControl.textDidEndEditingNotification,
            object: filteredKeyCell
        ))
        try wait(
            until: { mutationReady && mutationTable.numberOfRows == 2 },
            timeout: 5,
            failure: "Editing a filtered key did not update row membership"
        )
        guard try cellValues(in: mutationTable, column: 2, rows: 0..<2) == ["Grace", "Zoë"] else {
            throw QAError.failed("Filtered edit installed a stale display-to-source map")
        }
        mutationReady = false
        mutationView.qaClearFilters()
        try wait(until: { mutationReady }, timeout: 5, failure: "Edit regression filter clear did not finish")
        guard mutationDelegate.engine.undo(), try documentString(mutationDelegate.engine) == baseline else {
            throw QAError.failed("Could not undo filtered-key cell edit")
        }
        mutationReady = false
        mutationView.reloadDocument()
        try wait(until: { mutationReady }, timeout: 5, failure: "Filtered-key undo reload did not finish")

        mutationReady = false
        mutationView.qaCycleHeaderSort(column: 0)
        try wait(until: { mutationReady }, timeout: 5, failure: "Edit regression sort did not finish")
        guard let sortedKeyCell = mutationTable.view(
            atColumn: 1,
            row: 0,
            makeIfNecessary: true
        ) as? NSTextField else {
            throw QAError.failed("Sorted key cell was unavailable")
        }
        mutationView.controlTextDidBeginEditing(Notification(
            name: NSControl.textDidBeginEditingNotification,
            object: sortedKeyCell
        ))
        sortedKeyCell.stringValue = "9"
        mutationView.controlTextDidEndEditing(Notification(
            name: NSControl.textDidEndEditingNotification,
            object: sortedKeyCell
        ))
        try wait(
            until: {
                mutationReady
                    && (try? cellValues(in: mutationTable, column: 1, rows: 0..<4))
                        == ["2", "3", "4", "9"]
            },
            timeout: 5,
            failure: "Editing a sorted key did not update row order"
        )
        mutationReady = false
        mutationView.qaClearSort()
        try wait(until: { mutationReady }, timeout: 5, failure: "Edit regression sort clear did not finish")
        guard mutationDelegate.engine.undo(), try documentString(mutationDelegate.engine) == baseline else {
            throw QAError.failed("Could not undo sorted-key cell edit")
        }
        mutationReady = false
        mutationView.reloadDocument()
        try wait(until: { mutationReady }, timeout: 5, failure: "Sorted-key undo reload did not finish")

        mutationReady = false
        mutationView.qaAddRow(beforeSourceRecord: 2)
        try wait(until: { mutationReady }, timeout: 5, failure: "Adding a CSV row did not finish")
        let rowInserted = try documentString(mutationDelegate.engine)
        guard rowInserted != baseline,
              rowInserted.contains("comma, preserved\",true\n,,,\n2,Grace") else {
            throw QAError.failed("Add Row did not insert a complete empty record at the source location")
        }
        try assertUndoRedo(
            engine: mutationDelegate.engine,
            before: baseline,
            after: rowInserted,
            label: "Add Row"
        )
        guard mutationDelegate.engine.undo() else { throw QAError.failed("Could not restore Add Row baseline") }
        mutationReady = false
        mutationView.reloadDocument()
        try wait(until: { mutationReady }, timeout: 5, failure: "Row undo reload did not finish")

        mutationReady = false
        mutationView.qaDeleteRows(sourceRecords: [2])
        try wait(until: { mutationReady }, timeout: 5, failure: "Deleting a CSV row did not finish")
        let rowDeleted = try documentString(mutationDelegate.engine)
        guard !rowDeleted.contains("2,Grace") else {
            throw QAError.failed("Delete Row retained the selected source record")
        }
        try assertUndoRedo(
            engine: mutationDelegate.engine,
            before: baseline,
            after: rowDeleted,
            label: "Delete Row"
        )
        guard mutationDelegate.engine.undo() else { throw QAError.failed("Could not restore Delete Row baseline") }
        mutationReady = false
        mutationView.reloadDocument()
        try wait(until: { mutationReady }, timeout: 5, failure: "Row deletion undo reload did not finish")

        mutationReady = false
        mutationView.qaAddColumn(at: 2, name: "score")
        try wait(until: { mutationReady }, timeout: 5, failure: "Adding a CSV column did not finish")
        let columnInserted = try documentString(mutationDelegate.engine)
        guard columnInserted.hasPrefix("id,name,score,notes,active\n") else {
            throw QAError.failed("Add Column did not write the prompted header in the requested position")
        }
        try assertUndoRedo(
            engine: mutationDelegate.engine,
            before: baseline,
            after: columnInserted,
            label: "Add Column"
        )
        guard mutationDelegate.engine.undo() else { throw QAError.failed("Could not restore Add Column baseline") }
        mutationReady = false
        mutationView.reloadDocument()
        try wait(until: { mutationReady }, timeout: 5, failure: "Column insertion undo reload did not finish")

        mutationReady = false
        mutationView.qaDeleteColumn(2)
        try wait(until: { mutationReady }, timeout: 5, failure: "Deleting a CSV column did not finish")
        let columnDeleted = try documentString(mutationDelegate.engine)
        guard columnDeleted.hasPrefix("id,name,active\n"),
              !columnDeleted.contains("comma, preserved") else {
            throw QAError.failed("Delete Column did not remove the requested field from every record")
        }
        try assertUndoRedo(
            engine: mutationDelegate.engine,
            before: baseline,
            after: columnDeleted,
            label: "Delete Column"
        )

        let summaryURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "LighTxt-CSV-summary-QA-\(UUID().uuidString).csv"
        )
        defer { try? FileManager.default.removeItem(at: summaryURL) }
        try writeSummaryCSV(to: summaryURL)
        let sampledDelegate = try QACSVDelegate(url: summaryURL)
        let sampledView = CSVTableView(frame: NSRect(x: 0, y: 0, width: 700, height: 500))
        let sampledWindow = makeWindow(containing: sampledView, appearance: .aqua)
        _ = sampledWindow
        var sampledReady = false
        sampledView.onStatusChange = { _, busy in sampledReady = !busy }
        sampledView.editorDelegate = sampledDelegate
        try wait(until: { sampledReady }, timeout: 10, failure: "Summary sample fixture did not index")
        var sampledSummary: Result<String, Error>?
        sampledView.qaRequestColumnSummary(column: 1) { sampledSummary = $0 }
        try wait(until: { sampledSummary != nil }, timeout: 10, failure: "Sampled Column Summary did not finish")
        let sampledText = try sampledSummary!.get()
        guard sampledText.contains("Stratified sample across file"),
              sampledText.contains("Rows sampled=50000") else {
            throw QAError.failed("Sampled summary did not disclose its strategy and row count: \(sampledText)")
        }

        // A header-only file has no body row to right-click. Empty table
        // space must still expose and execute the first Add Row action.
        let headerOnlyURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "LighTxt-CSV-header-only-QA-\(UUID().uuidString).csv"
        )
        try Data("id,name\n".utf8).write(to: headerOnlyURL, options: .atomic)
        defer { try? FileManager.default.removeItem(at: headerOnlyURL) }
        let headerOnlyDelegate = try QACSVDelegate(url: headerOnlyURL)
        let headerOnlyView = CSVTableView(frame: NSRect(x: 0, y: 0, width: 700, height: 500))
        let headerOnlyWindow = makeWindow(containing: headerOnlyView, appearance: .aqua)
        _ = headerOnlyWindow
        var headerOnlyReady = false
        headerOnlyView.onStatusChange = { _, busy in headerOnlyReady = !busy }
        headerOnlyDelegate.onDocumentChange = { [weak headerOnlyView] in
            headerOnlyView?.reloadDocument()
        }
        headerOnlyView.editorDelegate = headerOnlyDelegate
        try wait(until: { headerOnlyReady }, timeout: 5, failure: "Header-only CSV did not index")
        guard let headerOnlyTable = descendant(of: headerOnlyView, as: NSTableView.self),
              headerOnlyTable.numberOfRows == 0,
              headerOnlyView.qaEmptySpaceContextMenuTitles == ["Add Row"] else {
            throw QAError.failed("Header-only CSV did not expose Add Row from empty table space")
        }
        headerOnlyReady = false
        guard headerOnlyView.qaPerformEmptySpaceContextMenuItem(named: "Add Row") else {
            throw QAError.failed("Header-only Add Row context-menu action was disabled")
        }
        try wait(
            until: { headerOnlyReady && headerOnlyTable.numberOfRows == 1 },
            timeout: 5,
            failure: "Header-only context-menu Add Row did not finish"
        )
        guard try documentString(headerOnlyDelegate.engine) == "id,name\n,\n" else {
            throw QAError.failed("Header-only context-menu Add Row wrote the wrong record")
        }

        let emptyURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "LighTxt-CSV-empty-QA-\(UUID().uuidString).csv"
        )
        FileManager.default.createFile(atPath: emptyURL.path, contents: Data())
        defer { try? FileManager.default.removeItem(at: emptyURL) }
        let emptyDelegate = try QACSVDelegate(url: emptyURL)
        let emptyView = CSVTableView(frame: NSRect(x: 0, y: 0, width: 700, height: 500))
        let emptyWindow = makeWindow(containing: emptyView, appearance: .aqua)
        emptyWindow.makeKeyAndOrderFront(nil)
        var emptyReady = false
        emptyView.onStatusChange = { _, busy in emptyReady = !busy }
        emptyDelegate.onDocumentChange = { [weak emptyView] in emptyView?.reloadDocument() }
        emptyView.editorDelegate = emptyDelegate
        try wait(until: { emptyReady }, timeout: 5, failure: "Empty CSV did not initialize")
        guard let emptyTable = descendant(of: emptyView, as: NSTableView.self),
              emptyTable.numberOfRows == 0,
              emptyTable.numberOfColumns == 1,
              emptyView.qaEmptySpaceContextMenuTitles == ["Add Row", "Add Column…"] else {
            throw QAError.failed("Zero-byte CSV did not begin with an empty table")
        }
        emptyReady = false
        guard emptyView.qaPerformEmptySpaceContextMenuItem(named: "Add Row") else {
            throw QAError.failed("Zero-byte Add Row context-menu action was disabled")
        }
        try wait(until: { emptyReady }, timeout: 5, failure: "Empty CSV Add Row did not finish")
        guard try documentString(emptyDelegate.engine) == "\n",
              emptyTable.numberOfRows == 1,
              emptyTable.numberOfColumns == 2 else {
            throw QAError.failed("Empty CSV Add Row did not bootstrap one editable field")
        }
        guard emptyDelegate.engine.undo(), try documentString(emptyDelegate.engine).isEmpty else {
            throw QAError.failed("Empty CSV Add Row was not undoable")
        }
        emptyReady = false
        emptyView.reloadDocument()
        try wait(until: { emptyReady }, timeout: 5, failure: "Empty row undo reload did not finish")

        emptyReady = false
        guard emptyView.qaPerformEmptySpaceContextMenuItem(
            named: "Add Column…",
            columnName: "title"
        ) else {
            throw QAError.failed("Zero-byte Add Column context-menu action was disabled")
        }
        try wait(until: { emptyReady }, timeout: 5, failure: "Empty CSV Add Column did not finish")
        let bootstrappedColumn = try documentString(emptyDelegate.engine)
        guard bootstrappedColumn == "title\n",
              emptyTable.numberOfRows == 0,
              emptyTable.numberOfColumns == 2,
              emptyView.qaColumnTitles == ["title"] else {
            throw QAError.failed("Empty CSV Add Column did not bootstrap a named header")
        }
        try assertUndoRedo(
            engine: emptyDelegate.engine,
            before: "",
            after: bootstrappedColumn,
            label: "Empty CSV Add Column"
        )

        let wideURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "LighTxt-CSV-wide-QA-\(UUID().uuidString).csv"
        )
        defer { try? FileManager.default.removeItem(at: wideURL) }
        try writeWideCSV(to: wideURL)
        let wideDelegate = try QACSVDelegate(url: wideURL)
        let wideView = CSVTableView(frame: NSRect(x: 0, y: 0, width: 800, height: 500))
        let wideWindow = makeWindow(containing: wideView, appearance: .aqua)
        _ = wideWindow
        var wideReady = false
        wideView.onStatusChange = { _, busy in wideReady = !busy }
        wideView.editorDelegate = wideDelegate
        try wait(until: { wideReady }, timeout: 5, failure: "512-column CSV did not initialize")
        let wideBefore = try documentString(wideDelegate.engine)
        wideView.qaAddColumn(at: 512, name: "must-not-be-hidden")
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
        guard try documentString(wideDelegate.engine) == wideBefore,
              wideView.qaColumnTitles.count == 512 else {
            throw QAError.failed("Add Column After rewrote a hidden 513th View column")
        }
        wideView.qaScrollDataColumnToVisible(511)
        try wait(
            until: { wideView.qaAccessibleFilterButtonColumns.contains(511) },
            timeout: 2,
            failure: "Horizontal scrolling did not materialize the far-column filter button"
        )
        wideReady = false
        wideView.qaApplyContainsFilter(column: 511, value: "511")
        try wait(until: { wideReady }, timeout: 5, failure: "Far-column filter did not finish")
        wideView.qaScrollDataColumnToVisible(0)
        let offsetBeforeChip = wideView.qaHorizontalOffset
        wideView.qaOpenFilterChip(column: 511)
        guard wideView.qaPopoverAnchoredToFilterChip,
              wideView.qaHorizontalOffset == offsetBeforeChip else {
            throw QAError.failed("Off-screen filter chip navigated back to its column instead of anchoring locally")
        }
        wideReady = false
        wideView.qaClearFilterChip(column: 511)
        try wait(until: { wideReady }, timeout: 5, failure: "Far-column chip did not clear")

        let stressURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "LighTxt-CSV-page-QA-\(UUID().uuidString).csv"
        )
        defer { try? FileManager.default.removeItem(at: stressURL) }
        try writeStressCSV(to: stressURL)
        let stressDelegate = try QACSVDelegate(url: stressURL)
        let stressView = CSVTableView(frame: NSRect(x: 0, y: 0, width: 1_000, height: 720))
        let stressWindow = makeWindow(containing: stressView, appearance: .aqua)
        _ = stressWindow
        var stressComplete = false
        var observeEdit = false
        var editRestartedIndexing = false
        var registrationStates: [Bool] = []
        var registrationStateObservedAtCommit: Bool?
        stressView.onStatusChange = { _, busy in
            stressComplete = !busy
            if observeEdit, busy { editRestartedIndexing = true }
        }
        stressView.onEditingRegistrationChange = { editing in
            registrationStates.append(editing)
        }
        stressDelegate.onCommit = {
            registrationStateObservedAtCommit = registrationStates.last
        }
        stressView.editorDelegate = stressDelegate
        try wait(until: { stressComplete }, timeout: 15, failure: "Stress CSV did not finish indexing")
        guard let stressTable = descendant(of: stressView, as: NSTableView.self),
              stressTable.numberOfRows == 96 else {
            throw QAError.failed("Stress CSV row count was not available")
        }

        // Row 63 maps to record 64 after the fixed header. Its page is not in
        // the 32-record initial cache; requesting it exercises the random page
        // miss path with 32 records near the 256 KiB presentation bound.
        let clock = ContinuousClock()
        let start = clock.now
        let initialCell = stressTable.view(atColumn: 2, row: 63, makeIfNecessary: true) as? NSTextField
        let enqueueElapsed = start.duration(to: clock.now)
        let enqueueMilliseconds = milliseconds(enqueueElapsed)
        guard enqueueMilliseconds < 20 else {
            throw QAError.failed("Random page request blocked main for \(enqueueMilliseconds) ms")
        }
        guard initialCell?.stringValue.isEmpty == true else {
            throw QAError.failed("Random page unexpectedly decoded synchronously")
        }

        var heartbeatObserved = false
        let heartbeatStart = clock.now
        DispatchQueue.main.async { heartbeatObserved = true }
        try wait(until: { heartbeatObserved }, timeout: 0.1, failure: "Main queue stalled during CSV page decode")
        let heartbeatMilliseconds = milliseconds(heartbeatStart.duration(to: clock.now))

        try wait(
            until: {
                let cell = stressTable.view(atColumn: 2, row: 63, makeIfNecessary: true) as? NSTextField
                return cell?.stringValue == "person-64"
            },
            timeout: 5,
            failure: "Background CSV page did not populate the requested row"
        )

        guard let editableCell = stressTable.view(
            atColumn: 2,
            row: 63,
            makeIfNecessary: true
        ) as? NSTextField else {
            throw QAError.failed("Could not resolve the random row's editable cell")
        }
        observeEdit = true
        stressView.controlTextDidBeginEditing(Notification(
            name: NSControl.textDidBeginEditingNotification,
            object: editableCell
        ))
        guard registrationStates.last == true else {
            throw QAError.failed("CSV editor did not register before a pending cell edit")
        }
        editableCell.stringValue = "person 64, edited"
        let editStart = clock.now
        stressView.controlTextDidEndEditing(Notification(
            name: NSControl.textDidEndEditingNotification,
            object: editableCell
        ))
        let editMilliseconds = milliseconds(editStart.duration(to: clock.now))
        guard editMilliseconds < 20, !editRestartedIndexing else {
            throw QAError.failed(
                "Middle-row edit discarded the completed sparse index (\(editMilliseconds) ms)"
            )
        }
        guard registrationStates.suffix(2).elementsEqual([true, false]),
              registrationStateObservedAtCommit == false else {
            throw QAError.failed(
                "CSV NSEditor registration was not transferred to the document change count"
            )
        }
        try wait(
            until: {
                let cell = stressTable.view(atColumn: 2, row: 63, makeIfNecessary: true) as? NSTextField
                return cell?.stringValue == "person 64, edited"
            },
            timeout: 5,
            failure: "Rebased index did not repopulate the edited middle row"
        )

        // A discarded active field must unregister and must not publish a
        // piece-table edit. This mirrors Cancel from the unsaved-changes sheet.
        guard let discardedCell = stressTable.view(
            atColumn: 2,
            row: 62,
            makeIfNecessary: true
        ) as? NSTextField else {
            throw QAError.failed("Could not resolve the discard-test cell")
        }
        let commitsBeforeDiscard = stressDelegate.commitCount
        stressView.controlTextDidBeginEditing(Notification(
            name: NSControl.textDidBeginEditingNotification,
            object: discardedCell
        ))
        discardedCell.stringValue = "must not persist"
        stressView.discardEditing()
        guard discardedCell.stringValue == "person-63",
              stressDelegate.commitCount == commitsBeforeDiscard,
              registrationStates.last == false else {
            throw QAError.failed("Discarding a pending CSV cell changed the document")
        }

        // Replace an in-flight query immediately. Only the second generation
        // may install a row map; the abandoned temporary map must be closed.
        stressComplete = false
        stressView.qaApplyContainsFilter(column: 1, value: "person-9")
        guard stressView.qaIsQueryLoadingOverlayVisible,
              stressView.qaQueryOverlayConsumesHitTest,
              stressView.qaPresentedTableAlpha < 0.5,
              !stressView.qaPresentedTableIsEnabled else {
            throw QAError.failed(
                "An in-flight filter left stale table rows looking current or interactive"
            )
        }
        stressView.qaApplyContainsFilter(column: 1, value: "person-1")
        try wait(
            until: {
                stressComplete
                    && !stressView.qaIsQueryLoadingOverlayVisible
                    && !stressView.qaQueryOverlayConsumesHitTest
                    && abs(stressView.qaPresentedTableAlpha - 1) < 0.01
            },
            timeout: 15,
            failure: "Replacement filter query did not finish"
        )
        guard stressTable.numberOfRows == 11,
              !stressView.qaIsQueryLoadingOverlayVisible,
              !stressView.qaQueryOverlayConsumesHitTest,
              abs(stressView.qaPresentedTableAlpha - 1) < 0.01,
              stressView.qaPresentedTableIsEnabled else {
            throw QAError.failed("A stale filter result replaced the newest 11-row query")
        }
        let replacementValues = try cellValues(
            in: stressTable,
            column: 2,
            rows: 0..<11,
            context: "replacement filter"
        )
        guard replacementValues.allSatisfy({ $0.contains("person-1") }) else {
            throw QAError.failed("Replacement filter displayed rows from a stale query generation")
        }
        stressComplete = false
        stressView.qaClearFilters()
        try wait(until: { stressComplete }, timeout: 15, failure: "Stress filter clear did not finish")

        // The pseudorandom numeric key produces a deliberately scattered
        // display-to-source map. Projected cache misses must decode only the
        // exact requested source record, settle once, and remain bounded.
        stressComplete = false
        stressView.qaCycleHeaderSort(column: 2)
        try wait(until: { stressComplete }, timeout: 15, failure: "Random-key sort did not finish")
        let projectedRows = Array(0..<24)
        let projectedSources = try projectedRows.map {
            try stressView.qaSourceRecord(forDisplayedRow: Int64($0))
        }
        guard Set(projectedSources).count == projectedSources.count,
              zip(projectedSources, projectedSources.dropFirst()).contains(where: {
                  abs($0.0 - $0.1) > 1
              }) else {
            throw QAError.failed("Sort fixture did not create a scattered source-record map")
        }
        stressView.qaResetRecordCache()
        stressView.qaRequestDisplayedRows(projectedRows)
        try wait(
            until: { stressView.qaPendingRecordLoadCount == 0 },
            timeout: 10,
            failure: "Exact-record projected cache requests did not settle"
        )
        let projectedValues = projectedRows.map {
            stressView.qaCachedValue(displayedRow: $0, column: 1) ?? ""
        }
        for (value, sourceRecord) in zip(projectedValues, projectedSources) {
            guard value == "person-\(sourceRecord)" else {
                throw QAError.failed("Projected cell decoded the wrong source record")
            }
        }
        let settledCache = stressView.qaCachedSourceRecords
        guard Set(projectedSources).isSubset(of: settledCache),
              settledCache.count <= 64 else {
            throw QAError.failed("Projected exact-record cache exceeded its 64-row bound")
        }
        stressView.qaRequestDisplayedRows(projectedRows)
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
        guard stressView.qaPendingRecordLoadCount == 0,
              stressView.qaCachedSourceRecords == settledCache else {
            throw QAError.failed("Settled projected rows re-enqueued and thrashed the cache")
        }

        // Inactive-window purging must release only decoded presentation rows.
        // The disk-backed sorted projection and AppKit selection remain live,
        // and no page may silently repopulate until explicit reactivation.
        let purgeSelection = IndexSet([1, 3, 5])
        let projectionRowCountBeforePurge = stressTable.numberOfRows
        stressTable.selectRowIndexes(purgeSelection, byExtendingSelection: false)
        guard stressView.purgeRebuildableResidentMemory(),
              !stressView.purgeRebuildableResidentMemory(),
              stressView.qaCachedSourceRecords.isEmpty,
              stressView.qaPendingRecordLoadCount == 0,
              stressTable.selectedRowIndexes == purgeSelection,
              stressTable.numberOfRows == projectionRowCountBeforePurge else {
            throw QAError.failed("Inactive CSV purge lost projection/selection or was not idempotent")
        }
        stressView.qaRequestDisplayedRows(projectedRows)
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
        guard stressView.qaCachedSourceRecords.isEmpty,
              stressView.qaPendingRecordLoadCount == 0 else {
            throw QAError.failed("Inactive CSV presentation repopulated decoded rows")
        }
        stressView.reactivateAfterResidentPurge()
        stressView.reactivateAfterResidentPurge()
        stressView.qaRequestDisplayedRows(projectedRows)
        try wait(
            until: { stressView.qaPendingRecordLoadCount == 0 },
            timeout: 10,
            failure: "Reactivated CSV presentation did not lazily restore rows"
        )
        let reactivatedSources = try projectedRows.map {
            try stressView.qaSourceRecord(forDisplayedRow: Int64($0))
        }
        guard stressTable.selectedRowIndexes == purgeSelection,
              reactivatedSources == projectedSources else {
            throw QAError.failed("CSV reactivation lost the selected rows or sorted projection")
        }


        // Record zero is intentionally absent from the bounded row cache after
        // the scattered requests above. Toggling header mode must still use
        // the dedicated record-zero parse, never an arbitrary cached row.
        stressComplete = false
        stressView.qaSetFirstRowIsHeader(false)
        try wait(until: { stressComplete }, timeout: 15, failure: "Header-off query did not finish")
        stressComplete = false
        stressView.qaSetFirstRowIsHeader(true)
        try wait(until: { stressComplete }, timeout: 15, failure: "Header-on query did not finish")
        guard stressView.qaColumnTitles == ["id", "name", "sort_key", "payload"] else {
            throw QAError.failed("Header toggle used an evicted/arbitrary cached data row for titles")
        }
        print(
            "CSV table QA passed: sort/filter/summary and row/column undo-redo; "
                + "4 fixture rows, 5 visible columns; random 8 MiB-bounded page "
                + "enqueued in \(String(format: "%.3f", enqueueMilliseconds)) ms, main heartbeat "
                + "\(String(format: "%.3f", heartbeatMilliseconds)) ms; middle-row index rebase "
                + "\(String(format: "%.3f", editMilliseconds)) ms; stale-query cancellation and "
                + "exact-record projected cache stable; projected-key edits, retained header, "
                + "empty bootstrap, and 512-column cap verified; accessibility + light/dark captures rendered"
                + "; native auto-hiding table scrollers are +2 pt"
        )
    }

    private static func makeWindow(
        containing view: NSView,
        appearance: NSAppearance.Name,
        styleMask: NSWindow.StyleMask = [.borderless]
    ) -> NSWindow {
        let requestedSize = view.frame.size
        let window = NSWindow(
            contentRect: view.bounds,
            styleMask: styleMask,
            backing: .buffered,
            defer: false
        )
        window.appearance = NSAppearance(named: appearance)
        view.autoresizingMask = [.width, .height]
        window.contentView = view
        window.setContentSize(requestedSize)
        view.frame = NSRect(origin: .zero, size: requestedSize)
        window.layoutIfNeeded()
        return window
    }

    private static func assertComfortScrollers(
        _ scrollView: NSScrollView,
        label: String
    ) throws {
        guard let verticalScroller = scrollView.verticalScroller as? LighTxtComfortScroller,
              let horizontalScroller = scrollView.horizontalScroller as? LighTxtComfortScroller else {
            throw QAError.failed("\(label) did not install both production comfort scrollers")
        }
        guard scrollView.autohidesScrollers else {
            throw QAError.failed("\(label) comfort scrollers were forced to remain visible")
        }
        guard LighTxtComfortScroller.isCompatibleWithOverlayScrollers else {
            throw QAError.failed("\(label) comfort scrollers disabled overlay compatibility")
        }
        for style in [NSScroller.Style.overlay, .legacy] {
            let native = NSScroller.scrollerWidth(for: .regular, scrollerStyle: style)
            let comfortable = LighTxtComfortScroller.scrollerWidth(
                for: .regular,
                scrollerStyle: style
            )
            guard abs((comfortable - native) - 2) < 0.01 else {
                throw QAError.failed(
                    "\(label) comfort delta changed for \(style): "
                        + "native \(native), comfortable \(comfortable)"
                )
            }
        }
        let nativeVerticalWidth = NSScroller.scrollerWidth(
            for: verticalScroller.controlSize,
            scrollerStyle: verticalScroller.scrollerStyle
        )
        let expectedVerticalWidth = LighTxtComfortScroller.scrollerWidth(
            for: verticalScroller.controlSize,
            scrollerStyle: verticalScroller.scrollerStyle
        )
        let nativeHorizontalHeight = NSScroller.scrollerWidth(
            for: horizontalScroller.controlSize,
            scrollerStyle: horizontalScroller.scrollerStyle
        )
        let expectedHorizontalHeight = LighTxtComfortScroller.scrollerWidth(
            for: horizontalScroller.controlSize,
            scrollerStyle: horizontalScroller.scrollerStyle
        )
        guard abs(verticalScroller.bounds.width - expectedVerticalWidth) < 0.5,
              verticalScroller.bounds.width >= nativeVerticalWidth + 1.5,
              abs(horizontalScroller.bounds.height - expectedHorizontalHeight) < 0.5,
              horizontalScroller.bounds.height >= nativeHorizontalHeight + 1.5 else {
            throw QAError.failed(
                "\(label) managed scrollers were not physically widened: "
                    + "vertical actual/native/expected \(verticalScroller.bounds.width)/"
                    + "\(nativeVerticalWidth)/\(expectedVerticalWidth), horizontal "
                    + "\(horizontalScroller.bounds.height)/\(nativeHorizontalHeight)/"
                    + "\(expectedHorizontalHeight)"
            )
        }
    }

    private static func settleLayout(window: NSWindow, view: CSVTableView) throws {
        for _ in 0..<3 {
            window.layoutIfNeeded()
            view.needsLayout = true
            view.layoutSubtreeIfNeeded()
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.025))
        }
    }

    private static func assertHeaderLayout(
        _ view: CSVTableView,
        column: Int,
        label: String
    ) throws {
        guard let geometry = view.qaHeaderGeometry(column: column) else {
            throw QAError.failed("CSV header geometry unavailable for \(label)")
        }

        let tolerance: CGFloat = 0.75
        func contains(_ outer: NSRect, _ inner: NSRect) -> Bool {
            outer.insetBy(dx: -tolerance, dy: -tolerance).contains(inner)
        }
        func separatedVertically(_ lhs: NSRect, _ rhs: NSRect) -> Bool {
            lhs.maxY <= rhs.minY + tolerance || rhs.maxY <= lhs.minY + tolerance
        }

        guard abs(geometry.header.height - 54) <= tolerance,
              abs(geometry.clipBounds.height - 54) <= tolerance,
              !geometry.title.intersects(geometry.filter),
              contains(geometry.clipBounds, geometry.titleInClip),
              contains(geometry.clipBounds, geometry.filterInClip),
              !geometry.drawnTitleInClip.isEmpty,
              !geometry.actualInputInClip.isEmpty,
              !geometry.actualTextInClip.isEmpty,
              !geometry.actualFunnelInClip.isEmpty,
              contains(geometry.clipBounds, geometry.drawnTitleInClip),
              contains(geometry.clipBounds, geometry.actualInputInClip),
              contains(geometry.clipBounds, geometry.actualTextInClip),
              contains(geometry.clipBounds, geometry.actualFunnelInClip),
              contains(geometry.filterInClip, geometry.actualInputInClip),
              contains(geometry.actualInputInClip, geometry.actualTextInClip),
              contains(geometry.filterInClip, geometry.actualFunnelInClip),
              geometry.interiorFrame.height < geometry.resolvedLayoutFrame.height,
              abs(geometry.resolvedLayoutFrame.height - geometry.header.height) <= tolerance,
              separatedVertically(geometry.drawnTitleInClip, geometry.actualInputInClip),
              separatedVertically(geometry.drawnTitleInClip, geometry.actualFunnelInClip),
              separatedVertically(geometry.drawnTitleInClip, geometry.actualTextInClip) else {
            throw QAError.failed(
                "CSV two-row header presentation failed for \(label): "
                    + "header=\(geometry.header), clip=\(geometry.clipBounds), "
                    + "title=\(geometry.titleInClip), drawnTitle=\(geometry.drawnTitleInClip), "
                    + "filter=\(geometry.filterInClip), input=\(geometry.actualInputInClip), "
                    + "text=\(geometry.actualTextInClip), funnel=\(geometry.actualFunnelInClip), "
                    + "interior=\(geometry.interiorFrame), resolved=\(geometry.resolvedLayoutFrame)"
            )
        }
    }

    /// Rasterizes the actual hosted header at 1x and 2x, then rejects a long horizontal
    /// luminance discontinuity inside the open filter-control interior. The
    /// inherited NSTableHeaderCell bezel that caused the installed regression
    /// scores near 1.0 here in both appearances; text and glyph pixels remain
    /// sparse and score far below the threshold.
    private static func assertNoHorizontalFilterRule(
        _ view: CSVTableView,
        column: Int,
        label: String,
        captureURL: URL? = nil
    ) throws {
        guard let geometry = view.qaHeaderGeometry(column: column),
              let table = descendant(of: view, as: NSTableView.self),
              let header = table.headerView,
              let clip = header.superview as? NSClipView else {
            throw QAError.failed("Header pixels unavailable for \(label)")
        }
        header.needsDisplay = true
        clip.needsDisplay = true
        header.display()

        let bounds = clip.bounds
        guard bounds.width > 0, bounds.height > 0 else {
            throw QAError.failed("Header bounds were empty for \(label)")
        }
        for scale in [CGFloat(1), CGFloat(2)] {
            guard
              let bitmap = NSBitmapImageRep(
                  bitmapDataPlanes: nil,
                  pixelsWide: Int(ceil(bounds.width * scale)),
                  pixelsHigh: Int(ceil(bounds.height * scale)),
                  bitsPerSample: 8,
                  samplesPerPixel: 4,
                  hasAlpha: true,
                  isPlanar: false,
                  colorSpaceName: .deviceRGB,
                  bytesPerRow: 0,
                  bitsPerPixel: 0
              ) else {
                throw QAError.failed("Could not allocate \(Int(scale))x header pixels for \(label)")
            }
            bitmap.size = bounds.size
            clip.cacheDisplay(in: bounds, to: bitmap)

            if scale == 2, let captureURL {
                guard let png = bitmap.representation(using: .png, properties: [:]) else {
                    throw QAError.failed("Could not encode header close-up for \(label)")
                }
                try png.write(to: captureURL, options: .atomic)
            }

            let localInput = geometry.actualInputInClip.offsetBy(
                dx: -bounds.minX,
                dy: -bounds.minY
            )
            let localFunnel = geometry.actualFunnelInClip.offsetBy(
                dx: -bounds.minX,
                dy: -bounds.minY
            )
            var sampleX: [Int] = []
            for rect in [localInput, localFunnel] {
                let lower = max(0, Int(ceil((rect.minX + 5) * scale)))
                let upper = min(bitmap.pixelsWide, Int(floor((rect.maxX - 5) * scale)))
                if lower < upper { sampleX.append(contentsOf: lower..<upper) }
            }

            // A wide fixture leaves a quiet tail after the final column. Sampling
            // it makes this sensitive to any full-width native bezel rule while
            // avoiding placeholder text and funnel glyphs entirely.
            let tailStart = Int(ceil((geometry.header.maxX - bounds.minX + 10) * scale))
            if bitmap.pixelsWide - tailStart >= Int(120 * scale) {
                sampleX.append(contentsOf: max(0, tailStart)..<max(0, bitmap.pixelsWide - Int(10 * scale)))
            }
            sampleX = Array(Set(sampleX)).sorted()
            guard sampleX.count >= Int(30 * scale) else {
                throw QAError.failed("Header pixel sample was too narrow at \(Int(scale))x for \(label)")
            }

            let localInterior = NSRect(
                x: 0,
                y: localInput.minY + 5,
                width: 1,
                height: max(0, localInput.height - 10)
            )
            let referenceDistance = max(2, Int(round(2 * scale)))
            func luminance(x: Int, y: Int) -> CGFloat? {
                guard x >= 0,
                      x < bitmap.pixelsWide,
                      y >= 0,
                      y < bitmap.pixelsHigh,
                      let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else {
                    return nil
                }
                return 0.2126 * color.redComponent
                    + 0.7152 * color.greenComponent
                    + 0.0722 * color.blueComponent
            }

            var maximumRunRatio: CGFloat = 0
            var maximumRunRow = -1
            for y in referenceDistance..<(bitmap.pixelsHigh - referenceDistance) {
                let pointY = CGFloat(y) / scale
                let mirroredPointY = bounds.height - pointY
                guard localInterior.contains(NSPoint(x: 0.5, y: pointY))
                        || localInterior.contains(NSPoint(x: 0.5, y: mirroredPointY)) else {
                    continue
                }
                var discontinuities = 0
                var sampled = 0
                for x in sampleX {
                    guard let current = luminance(x: x, y: y),
                          let before = luminance(x: x, y: y - referenceDistance),
                          let after = luminance(x: x, y: y + referenceDistance) else { continue }
                    sampled += 1
                    let surrounding = (before + after) / 2
                    if abs(current - surrounding) > 0.025 { discontinuities += 1 }
                }
                guard sampled > 0 else { continue }
                let ratio = CGFloat(discontinuities) / CGFloat(sampled)
                if ratio > maximumRunRatio {
                    maximumRunRatio = ratio
                    maximumRunRow = y
                }
            }
            guard maximumRunRatio < 0.65 else {
                throw QAError.failed(
                    "Horizontal rule crosses filter controls for \(label) at \(Int(scale))x: "
                        + "row=\(maximumRunRow), run=\(String(format: "%.3f", maximumRunRatio))"
                )
            }
        }
    }

    private static func writeStressCSV(to url: URL) throws {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.write(contentsOf: Data("id,name,sort_key,payload\n".utf8))
        let payload = Data(repeating: 0x61, count: (256 << 10) - 64)
        for row in 1...96 {
            let sortKey = (row * 37) % 97
            try handle.write(contentsOf: Data("\(row),person-\(row),\(sortKey),".utf8))
            try handle.write(contentsOf: payload)
            try handle.write(contentsOf: Data("\n".utf8))
        }
    }

    private static func writeSummaryCSV(to url: URL) throws {
        var data = Data("id,group\n".utf8)
        for row in 0..<50_128 {
            data.append(contentsOf: "\(row),group-\(row % 7)\n".utf8)
        }
        try data.write(to: url, options: .atomic)
    }

    private static func writeWideCSV(to url: URL) throws {
        let header = (0..<512).map { "column_\($0)" }.joined(separator: ",")
        let values = (0..<512).map(String.init).joined(separator: ",")
        try Data("\(header)\n\(values)\n".utf8).write(to: url, options: .atomic)
    }

    private static func cellValues(
        in table: NSTableView,
        column: Int,
        rows: Range<Int>,
        context: String = "table"
    ) throws -> [String] {
        var values: [String] = []
        values.reserveCapacity(rows.count)
        for row in rows {
            var value: String?
            try wait(
                until: {
                    value = (table.view(
                        atColumn: column,
                        row: row,
                        makeIfNecessary: true
                    ) as? NSTextField)?.stringValue
                    return value?.isEmpty == false
                },
                timeout: 5,
                failure: "CSV \(context) cell \(row),\(column) did not populate"
            )
            values.append(value ?? "")
        }
        return values
    }

    private static func documentString(_ engine: FileBackedPieceTable) throws -> String {
        let snapshot = try engine.snapshot()
        return try snapshot.utf8String(in: 0..<snapshot.byteCount)
    }

    private static func assertUndoRedo(
        engine: FileBackedPieceTable,
        before: String,
        after: String,
        label: String
    ) throws {
        guard engine.undo(), try documentString(engine) == before else {
            throw QAError.failed("\(label) was not installed as one undoable byte result")
        }
        guard engine.redo(), try documentString(engine) == after else {
            throw QAError.failed("\(label) redo did not restore the exact byte result")
        }
    }

    private static func render(_ view: NSView, overlay: NSView? = nil, to url: URL) throws {
        view.layoutSubtreeIfNeeded()
        guard let baseBitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            throw QAError.failed("Could not create CSV capture buffer")
        }
        view.cacheDisplay(in: view.bounds, to: baseBitmap)

        let bitmap: NSBitmapImageRep
        if let overlay {
            overlay.layoutSubtreeIfNeeded()
            guard let overlayBitmap = overlay.bitmapImageRepForCachingDisplay(in: overlay.bounds),
                  let composite = NSBitmapImageRep(
                      bitmapDataPlanes: nil,
                      pixelsWide: Int(view.bounds.width.rounded(.up)),
                      pixelsHigh: Int(view.bounds.height.rounded(.up)),
                      bitsPerSample: 8,
                      samplesPerPixel: 4,
                      hasAlpha: true,
                      isPlanar: false,
                      colorSpaceName: .deviceRGB,
                      bytesPerRow: 0,
                      bitsPerPixel: 0
                  ),
                  let context = NSGraphicsContext(bitmapImageRep: composite) else {
                throw QAError.failed("Could not create active-filter capture buffer")
            }
            overlay.cacheDisplay(in: overlay.bounds, to: overlayBitmap)
            composite.size = view.bounds.size
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            baseBitmap.draw(in: view.bounds)

            let panelRect = NSRect(
                x: min(max(150, view.bounds.width * 0.18), view.bounds.width - overlay.bounds.width - 18),
                y: max(18, view.bounds.height - overlay.bounds.height - 72),
                width: overlay.bounds.width,
                height: overlay.bounds.height
            )
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.24)
            shadow.shadowBlurRadius = 12
            shadow.shadowOffset = NSSize(width: 0, height: -3)
            NSGraphicsContext.saveGraphicsState()
            shadow.set()
            LighTxtTheme.resolved(
                NSColor.windowBackgroundColor,
                for: overlay.effectiveAppearance
            ).setFill()
            NSBezierPath(roundedRect: panelRect, xRadius: 10, yRadius: 10).fill()
            NSGraphicsContext.restoreGraphicsState()
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(roundedRect: panelRect, xRadius: 10, yRadius: 10).addClip()
            overlayBitmap.draw(in: panelRect)
            NSGraphicsContext.restoreGraphicsState()
            NSGraphicsContext.restoreGraphicsState()
            bitmap = composite
        } else {
            bitmap = baseBitmap
        }

        guard let png = bitmap.representation(using: .png, properties: [:]) else {
            throw QAError.failed("Could not encode CSV capture")
        }
        try png.write(to: url, options: .atomic)
    }

    private static func checkAsync(_ work: @escaping @MainActor () async throws -> Void) throws {
        var result: Result<Void, Error>?
        Task {
            do { try await work(); result = .success(()) }
            catch { result = .failure(error) }
        }
        try wait(until: { result != nil }, timeout: 15, failure: "Table operation timed out")
        try result?.get()
    }

    private static func checkTablePreferences(in directory: URL) throws {
        let settings = LighTxtSettings.shared
        let original = settings.tables
        defer { settings.tables = original }
        var options = TablePreferences()
        options.density = .compact
        options.headerMode = .always
        options.alternatingRows = false
        options.freezeFirstColumn = true
        options.distinguishEmptyValues = true
        options.columnWidth = 230
        options.copyWithHeaders = true
        options.statistics = [.selected, .sum]
        settings.tables = options

        let url = directory.appendingPathComponent("preferences.csv")
        let rows = (1...120).map { "\($0),,3,4,5,6,7" }
        let text = (["1,2,3,4,5,6,7,8"] + rows).joined(separator: "\n") + "\n"
        try text.write(to: url, atomically: true, encoding: .utf8)
        let delegate = try QACSVDelegate(url: url)
        let view = CSVTableView(frame: NSRect(x: 0, y: 0, width: 960, height: 480))
        let window = makeWindow(containing: view, appearance: .aqua)
        window.makeKeyAndOrderFront(nil)
        defer { view.deactivate(); window.close(); withExtendedLifetime(delegate) {} }
        view.editorDelegate = delegate
        view.restoreVisibleRow(45)
        guard let table = descendant(of: view, as: CSVRangeTableView.self),
              let bar = descendant(of: view, as: CSVAnalysisBar.self) else {
            throw QAError.failed("Missing preferences test grid")
        }
        try wait(until: { view.completedDataRowCount == 120 && table.numberOfRows == 120 },
                 timeout: 5, failure: "Forced CSV header did not take effect")
        try settleLayout(window: window, view: view)
        try wait(until: {
            (table.view(atColumn: 1, row: 45, makeIfNecessary: true) as? NSTextField)?.stringValue == "46"
                && (table.view(atColumn: 2, row: 45, makeIfNecessary: true) as? NSTextField)?.placeholderString == "Empty"
        }, timeout: 5, failure: "Restored CSV page did not finish loading")
        guard view.firstVisibleRow == 45, table.rowHeight == 22, !table.usesAlternatingRowBackgroundColors,
              table.tableColumns[1].width == 230 else {
            throw QAError.failed("Table density, initial width or scroll restore failed: \(String(describing: view.firstVisibleRow))")
        }
        view.qaScrollDataColumnToVisible(7)
        try settleLayout(window: window, view: view)
        guard let frozen = table.frozenColumn, frozen.index == 1,
              table.column(at: NSPoint(x: table.visibleRect.minX + 20, y: table.visibleRect.minY + 10)) == 1,
              view.qaAccessibleFilterButtonColumns.contains(0),
              let header = table.headerView, abs(header.headerRect(ofColumn: 1).minX - table.visibleRect.minX) < 1,
              let field = table.view(atColumn: 1, row: 45, makeIfNecessary: false) as? NSTextField,
              abs(field.frame.minX - table.visibleRect.minX) < 1, field.isEditable, field.stringValue == "46" else {
            throw QAError.failed("Scrolled CSV data cell, header or hit testing did not stay frozen at the leading edge")
        }
        try render(view, to: directory.appendingPathComponent("csv-frozen-column.png"))
        table.selectCell(.init(row: 45, column: 1), extending: false)
        table.selectCell(.init(row: 45, column: 2), extending: true)
        try wait(until: { bar.qaStatistics == "Cells 2   ·   Sum 46" },
                 timeout: 5, failure: "Selection footer did not honor enabled statistics")
        try checkAsync {
            guard try await bar.selectedText() == "1\t2\n46\t",
                  try await bar.selectedText(includingHeaders: false) == "46\t" else {
                throw QAError.failed("Default and explicit copy choices did not preserve raw CSV values")
            }
        }
        guard let empty = table.view(atColumn: 2, row: 45, makeIfNecessary: true) as? NSTextField,
              let missing = table.view(atColumn: 8, row: 45, makeIfNecessary: true) as? NSTextField,
              empty.stringValue.isEmpty, missing.stringValue.isEmpty,
              empty.placeholderString == "Empty", missing.placeholderString == "Missing" else {
            throw QAError.failed("CSV empty and absent values were conflated or edited")
        }
        settings.tables.statistics = []
        guard bar.qaStatistics.isEmpty else { throw QAError.failed("Selection statistics did not hide") }
        settings.tables.freezeFirstColumn = false
        settings.tables.autoSizeColumns = true
        settings.tables.headerMode = .never
        try settleLayout(window: window, view: view)
        guard table.frozenColumn == nil, table.tableColumns[1].width < 230, table.numberOfRows == 120,
              try documentString(delegate.engine) == text else {
            throw QAError.failed("Live sizing or header preferences reinterpreted an open document")
        }
        let secondDelegate = try QACSVDelegate(url: url)
        view.editorDelegate = secondDelegate
        try wait(until: { view.completedDataRowCount == 121 },
                 timeout: 5, failure: "Never use headers was ignored on the next document")
        view.qaSetFirstRowIsHeader(true)
        guard view.completedDataRowCount == 120 else {
            throw QAError.failed("Per-document header override was ignored")
        }
        withExtendedLifetime(secondDelegate) {}
    }

    private static func checkExportAndProjectionIntegrity(in directory: URL) throws {
        let view = CSVTableView(frame: NSRect(x: 0, y: 0, width: 800, height: 360))
        let url = directory.appendingPathComponent("integrity.csv")
        var ready = false
        view.onStatusChange = { _, busy in ready = !busy }
        func load(_ text: String, header: Bool = true) throws -> QACSVDelegate {
            try text.write(to: url, atomically: true, encoding: .utf8)
            let delegate = try QACSVDelegate(url: url)
            delegate.onDocumentChange = { [weak view] in view?.reloadDocument() }
            ready = false
            view.editorDelegate = delegate
            try wait(until: { ready }, timeout: 5, failure: "Integrity fixture did not index")
            view.qaSetFirstRowIsHeader(header)
            return delegate
        }
        func export(_ format: TabularExportFormat, visibleOnly: Bool = false, existing: Bool = false) throws -> URL {
            let destination = directory.appendingPathComponent("integrity-\(UUID().uuidString).\(format.preferredPathExtension)")
            if existing { try Data("existing".utf8).write(to: destination) }
            view.qaExportCurrentView(to: destination, format: format, visibleOnly: visibleOnly)
            try wait(until: { !view.isExporting }, timeout: 15, failure: "CSV table export timed out")
            return destination
        }
        let wide = (0..<513).map { "column\($0)" }.joined(separator: ",")
        var memoryNames: [String]?
        view.onLoadInMemoryRequest = { _, _, names in memoryNames = names }
        for (text, record) in [
            ("a,b\n" + String(repeating: "1,2\n", count: 40) + "3,4,DO_NOT_DROP\n", 42),
            (wide + "\n" + wide + "\n", 1),
        ] {
            let delegate = try load(text)
            if record == 1 {
                view.qaRequestLoadInMemory()
                try wait(until: { delegate.lastError != nil || memoryNames != nil }, timeout: 5,
                         failure: "Wide header import did not finish")
                guard memoryNames == nil, delegate.lastError?.localizedDescription.contains("513") == true else {
                    throw QAError.failed("CSV in-memory import dropped header fields")
                }
            }
            for format in [TabularExportFormat.csv, .jsonLines, .parquet] {
                let destination = try export(format, existing: true)
                guard delegate.lastError?.localizedDescription.contains("Record \(record) ") == true,
                      try Data(contentsOf: destination) == Data("existing".utf8) else {
                    throw QAError.failed("A wider record silently replaced the \(format) export")
                }
            }
            let visible = try String(contentsOf: export(.csv, visibleOnly: true), encoding: .utf8)
            guard visible.hasSuffix(record == 1 ? "column511\n" : "3,4\n") else {
                throw QAError.failed("Explicit visible-only export was incorrect")
            }
        }
        let longName = String(repeating: "X", count: 70_000) + "_END"
        var delegate = try load("\(longName),b\n1,2\n")
        view.qaRequestLoadInMemory()
        try wait(until: { memoryNames != nil }, timeout: 5, failure: "Missing long-header import request")
        guard memoryNames == [longName, "b"] else { throw QAError.failed("The resident import used a shortened header") }
        guard try String(contentsOf: export(.csv), encoding: .utf8) == "\(longName),b\n1,2\n",
              try String(contentsOf: export(.jsonLines), encoding: .utf8).contains(longName) else {
            throw QAError.failed("The export used a shortened header")
        }
        guard try Data(contentsOf: export(.parquet, existing: true)) == Data("existing".utf8),
              delegate.lastError != nil else { throw QAError.failed("An oversized Parquet header was truncated") }

        delegate = try load("group,amount\nA,10\nB,20\n")
        view.qaMoveDataColumn(1, toVisualIndex: 1)
        guard try String(contentsOf: export(.csv), encoding: .utf8) == "amount,group\n10,A\n20,B\n",
              try String(contentsOf: export(.jsonLines), encoding: .utf8).hasPrefix("{\"amount\":\"10\",\"group\":\"A\"}") else {
            throw QAError.failed("CSV and JSON Lines exports must follow the grid's visual order")
        }
        let parquet = try export(.parquet)
        try checkAsync {
            let service = try ParquetQueryService(url: parquet)
            let metadata = try await service.open()
            let page = try await service.page(offset: 0, limit: 2)
            await service.close()
            guard metadata.columns.map(\.name) == ["amount", "group"], page.rows[0].map(\.value) == ["10", "A"] else {
                throw QAError.failed("Parquet export did not retain displayed column order")
            }
        }
        guard let table = descendant(of: view, as: CSVRangeTableView.self),
              let bar = descendant(of: view, as: CSVAnalysisBar.self) else { throw QAError.failed("Missing CSV table") }
        for _ in 0..<2 {
            ready = false
            view.qaCycleHeaderSort(column: 1)
            try wait(until: { ready }, timeout: 5, failure: "Integrity fixture sort failed")
        }
        table.selectAll(nil)
        try checkAsync {
            guard try await bar.selectedText(includingHeaders: true) == "amount\tgroup\n20\tB\n10\tA" else {
                throw QAError.failed("Copy lost the displayed sort or column order")
            }
        }
        delegate.isSourceTextValidated = false
        try checkAsync {
            do {
                _ = try await bar.selectedText()
                throw QAError.failed("Unvalidated CSV source could be copied")
            } catch is CSVAnalysisError {}
        }
        delegate.isSourceTextValidated = true
        // Simulate a transcoded document and subsequent Save As while the
        // table still holds the UTF-8 working snapshot.
        guard let originalBytes = "group,amount\nA,10\nB,20\n".data(using: .utf16) else {
            throw QAError.failed("Could not build the UTF-16 export fixture")
        }
        for format in TabularExportFormat.allCases {
            let originalURL = directory.appendingPathComponent("protected-\(format.preferredPathExtension).csv")
            try originalBytes.write(to: originalURL)
            delegate.originalSourceURL = originalURL
            view.qaExportCurrentView(to: originalURL, format: format, visibleOnly: format == .csv)
            try wait(until: { !view.isExporting }, timeout: 5, failure: "Source protection timed out")
            guard delegate.lastError as? LighTxtCoreError == .copyDestinationMatchesDocument else {
                throw QAError.failed("Table export was allowed to target the original file")
            }
            try checkAsync {
                do {
                    _ = try await bar.selectedText(destination: .init(originalURL))
                    throw QAError.failed("TSV selection was allowed to target the original file")
                } catch LighTxtCoreError.copyDestinationMatchesDocument {}
            }
            guard try Data(contentsOf: originalURL) == originalBytes else {
                throw QAError.failed("An export overwrote the original file")
            }
        }
        ready = false
        view.qaApplyContainsFilter(column: 0, value: "A")
        try wait(until: { ready && table.numberOfRows == 1 }, timeout: 5, failure: "Group filter did not apply")
        guard view.completedDataRowCount == 2 else { throw QAError.failed("Import count used filtered rows") }
        ready = false
        view.qaDeleteColumn(0)
        try wait(until: { ready && table.numberOfRows == 2 }, timeout: 5, failure: "Column deletion did not finish")
        try checkAsync {
            guard let source = try bar.source?(true) else { throw QAError.failed("No pivot source") }
            let result = try await CSVPivotResult.calculate(dimensions: [], metrics: [.init(operation: .sum, field: 0)],
                scan: source.scan, knownRowCount: source.rowCount)
            guard source.rowCount == 2, result.recordCount == 2, result.rows.first?.values == [30] else {
                throw QAError.failed("A deleted column's filter was reapplied to pivot metrics")
            }
        }
        withExtendedLifetime(delegate) {}
        let original = "\u{FEFF}1,20\r\n2,40\r\n3,60\r\n"
        delegate = try load(original, header: false)
        ready = false
        view.qaDeleteRows(sourceRecords: [0, 1])
        try wait(until: { ready && table.numberOfRows == 1 }, timeout: 5, failure: "Row deletion did not finish")
        let expected = Data("\u{FEFF}3,60\r\n".utf8)
        guard try delegate.engine.snapshot().materializedData() == expected, delegate.engine.undo(),
              try delegate.engine.snapshot().materializedData() == Data(original.utf8), delegate.engine.redo() else {
            throw QAError.failed("Deleting rows altered the BOM or could not be undone")
        }
        try delegate.engine.save()
        guard try FileBackedPieceTable(opening: url).snapshot().materializedData() == expected else {
            throw QAError.failed("Reopened CSV did not preserve the BOM")
        }
        view.deactivate()
    }

    private static func checkCellAnalysis(in directory: URL) throws {
        let url = directory.appendingPathComponent("contributions.csv")
        try """
            Date,Employee,Employer,Total
            7/10/2026,$468.62,$205.02,$673.64
            6/30/2026,"$7,558.33","$2,588.50","$10,146.83"
            7/15/2026,$0.00,$0.00,$0.00
            7/25/2026,$9.25,$10.75,$20.00
            """.write(to: url, atomically: true, encoding: .utf8)
        let delegate = try QACSVDelegate(url: url)
        let view = CSVTableView(frame: NSRect(x: 0, y: 0, width: 1_000, height: 500))
        let window = makeWindow(containing: view, appearance: .aqua)
        window.makeKeyAndOrderFront(nil)
        defer { view.deactivate(); window.close() }
        view.editorDelegate = delegate
        guard let table = descendant(of: view, as: NSTableView.self),
              let bar = descendant(of: view, as: CSVAnalysisBar.self),
              let pivot = descendants(of: bar, as: NSButton.self).first(where: { $0.title == "PivotViz…" }),
              let content = window.contentView else { throw QAError.failed("CSV analysis controls unavailable") }
        try wait(until: { table.numberOfRows == 4 && view.qaCachedValue(displayedRow: 0, column: 1) == "$468.62" },
                 timeout: 5, failure: "Contribution header or first displayed currency row is incorrect")
        window.layoutIfNeeded()

        func gesture(row: Int, column: Int, to end: (row: Int, column: Int)? = nil,
                     flags: NSEvent.ModifierFlags = [], clicks: Int = 1) throws {
            func event(_ type: NSEvent.EventType, _ row: Int, _ column: Int) throws -> NSEvent {
                let rect = table.frameOfCell(atColumn: column, row: row)
                let location = table.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
                guard let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: flags,
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: clicks, pressure: 1)
                else { throw QAError.failed("Could not create CSV selection event") }
                return event
            }
            let down = try event(.leftMouseDown, row, column)
            let location = content.superview?.convert(down.locationInWindow, from: nil) ?? down.locationInWindow
            guard let target = content.hitTest(location), target === table || target.isDescendant(of: table)
            else { throw QAError.failed("CSV cell or gutter did not hit its table") }
            target.mouseDown(with: down)
            let last = end ?? (row, column)
            if end != nil { target.mouseDragged(with: try event(.leftMouseDragged, last.row, last.column)) }
            target.mouseUp(with: try event(.leftMouseUp, last.row, last.column))
        }

        func expectStats(cells: Int, numbers: Int, sum: Double, median: Double? = nil) throws {
            func format(_ value: Double) -> String { value.formatted(.number.precision(.significantDigits(1...10))) }
            var expected = ["Cells \(cells)", "Numeric \(numbers)", "Sum \(format(sum))"]
            if let median { expected.append("Median \(format(median))") }
            try wait(until: {
                descendants(of: bar, as: NSTextField.self).contains { field in
                    let parts = field.stringValue.components(separatedBy: "·").map { $0.trimmingCharacters(in: .whitespaces) }
                    return expected.allSatisfy(parts.contains)
                }
            }, timeout: 5, failure: "Missing contribution statistics \(expected)")
        }

        func background(row: Int, column: Int) throws -> NSColor {
            let frame = table.frameOfCell(atColumn: column, row: row)
            let sample = NSRect(x: frame.maxX - 12, y: frame.midY - 2, width: 4, height: 4)
            guard let bitmap = table.bitmapImageRepForCachingDisplay(in: sample)
            else { throw QAError.failed("Could not capture a displayed CSV cell") }
            table.cacheDisplay(in: sample, to: bitmap)
            guard let color = bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.deviceRGB)
            else { throw QAError.failed("Could not read CSV cell background") }
            return color
        }
        func colorDistance(_ a: NSColor, _ b: NSColor) -> CGFloat {
            max(abs(a.redComponent - b.redComponent), abs(a.greenComponent - b.greenComponent),
                abs(a.blueComponent - b.blueComponent))
        }
        let dataBackground = try background(row: 0, column: 2)
        let neighborBackground = try background(row: 0, column: 3)
        try gesture(row: 0, column: 2)
        try expectStats(cells: 1, numbers: 1, sum: 468.62)
        guard try colorDistance(dataBackground, background(row: 0, column: 2)) > 0.04,
              try colorDistance(neighborBackground, background(row: 0, column: 3)) < 0.02 else {
            throw QAError.failed("A single data cell did not visibly highlight on its own")
        }
        guard table.selectedRowIndexes.isEmpty else { throw QAError.failed("A cell click also selected its row") }
        try gesture(row: 0, column: 3, flags: .shift)
        try expectStats(cells: 2, numbers: 2, sum: 673.64, median: 336.82)
        try gesture(row: 0, column: 2, to: (1, 3))
        try expectStats(cells: 4, numbers: 4, sum: 10_820.47, median: 1_528.56)

        try gesture(row: 0, column: 0)
        guard table.selectedRowIndexes == IndexSet(integer: 0) else { throw QAError.failed("Gutter click did not select row one") }
        try expectStats(cells: 4, numbers: 3, sum: 1_347.28)
        try gesture(row: 3, column: 0, flags: .command)
        guard table.selectedRowIndexes == IndexSet([0, 3]) else { throw QAError.failed("Command-click lost disjoint rows") }
        try expectStats(cells: 8, numbers: 6, sum: 1_387.28)
        try gesture(row: 3, column: 0, flags: .command)
        guard table.selectedRowIndexes == IndexSet(integer: 0) else { throw QAError.failed("Command-click did not toggle a row off") }
        try gesture(row: 1, column: 0)
        try gesture(row: 3, column: 0, flags: .shift)
        guard table.selectedRowIndexes == IndexSet(integersIn: 1..<4) else { throw QAError.failed("Shift-click did not extend gutter rows") }
        try gesture(row: 2, column: 0, to: (0, 0))
        guard table.selectedRowIndexes == IndexSet(integersIn: 0..<3) else { throw QAError.failed("Reverse gutter drag lost rows") }
        try gesture(row: 0, column: 2)
        guard table.selectedRowIndexes.isEmpty else { throw QAError.failed("Data click retained previous whole rows") }
        table.selectAll(nil)
        try expectStats(cells: 16, numbers: 12, sum: 21_680.94)

        try gesture(row: 0, column: 2, clicks: 2)
        guard let editor = window.firstResponder as? NSTextView, editor.isFieldEditor, editor.string == "$468.62"
        else { throw QAError.failed("Double-click did not edit the selected currency cell") }
        editor.selectAll(nil)
        editor.insertText("$500.00", replacementRange: editor.selectedRange())
        guard let edited = try bar.source?(true),
              try delegate.engine.snapshot().utf8String(in: 0..<delegate.editorDocumentByteCount).contains("$500.00,$205.02")
        else { throw QAError.failed("Currency text entered in the field editor did not commit to the CSV") }
        try checkAsync {
            let result = try await CSVPivotResult.calculate(dimensions: [], metrics: [.init(operation: .sum, field: 1)],
                scan: edited.scan, knownRowCount: edited.rowCount)
            guard result.rows.first?.values == [8_067.58] else {
                throw QAError.failed("Pivot captured the snapshot before the final field edit")
            }
        }

        pivot.performClick(nil)
        guard let sideWindow = NSApp.windows.first(where: { $0 !== window && $0.title.hasPrefix("PivotViz") && $0.isVisible })
        else { throw QAError.failed("PivotViz did not open a separate window from the CSV") }
        sideWindow.close()
    }

    private static func descendant<T: NSView>(of root: NSView, as type: T.Type) -> T? {
        if let match = root as? T { return match }
        for child in root.subviews {
            if let match = descendant(of: child, as: type) { return match }
        }
        return nil
    }

    private static func descendants<T: NSView>(of root: NSView, as type: T.Type) -> [T] {
        var matches: [T] = []
        if let match = root as? T { matches.append(match) }
        for child in root.subviews {
            matches.append(contentsOf: descendants(of: child, as: type))
        }
        return matches
    }

    private static func wait(
        until condition: () -> Bool,
        timeout: TimeInterval,
        failure: String
    ) throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.005))
        }
        guard condition() else { throw QAError.failed(failure) }
    }

    private static func milliseconds(_ duration: Duration) -> Double {
        let components = duration.components
        return Double(components.seconds) * 1_000
            + Double(components.attoseconds) / 1_000_000_000_000_000
    }

    private enum QAError: Error, LocalizedError {
        case usage
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .usage:
                return "Usage: csv-table-qa <small-fixture.csv> <capture-directory>"
            case let .failed(message):
                return message
            }
        }
    }
}

@MainActor
private final class QACSVDelegate: CSVMutationEditorDelegate, LighTxtDocumentSession {
    let engine: FileBackedPieceTable
    var originalSourceURL: URL?
    private(set) var lastError: Error?
    private(set) var commitCount = 0
    var onCommit: (() -> Void)?
    var onDocumentChange: (() -> Void)?
    var deferColumnMutations = false
    private var deferredColumnMutation: (() -> Void)?

    init(url: URL) throws { engine = try FileBackedPieceTable(opening: url) }

    var editorDocumentByteCount: Int64 { engine.byteCount }
    var editorSyntaxFileType: SyntaxFileType { .csv }
    var isReadOnly: Bool { false }
    var isSourceTextValidated = true
    func setDelimitedTextDelimiter(_ delimiter: DelimitedTextDelimiter) {}
    func editorSnapshot() throws -> DocumentSnapshot { try engine.snapshot() }
    func editorReadBytes(in range: Range<Int64>) throws -> Data {
        try engine.snapshot().data(in: range)
    }
    func editorReplaceBytes(in range: Range<Int64>, with bytes: Data) throws {
        try engine.replace(byteRange: range, with: bytes)
    }
    func editorApplyCSVRowEdits(
        _ edits: [ByteEdit],
        replacing snapshot: DocumentSnapshot,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        let result = Result {
            try engine.replaceAtomically(edits: edits, replacing: snapshot)
        }
        if case .success = result { onDocumentChange?() }
        completion(result)
    }
    func editorApplyCSVColumnMutation(
        _ mutation: CSVColumnMutation,
        snapshot: DocumentSnapshot,
        index: CSVRowIndex,
        progress: @escaping (CSVColumnRewriteProgress) -> Void,
        completion: @escaping (Result<CSVColumnRewriteResult, Error>) -> Void
    ) {
        let perform = { [weak self] in
            guard let self else { return }
            let result = Result {
                try self.engine.applyCSVColumnMutation(
                    mutation,
                    snapshot: snapshot,
                    index: index,
                    progress: progress
                )
            }
            if case .success = result { self.onDocumentChange?() }
            completion(result)
        }
        if deferColumnMutations {
            deferredColumnMutation = perform
        } else {
            perform()
        }
    }
    func completeDeferredColumnMutation() {
        let pending = deferredColumnMutation
        deferredColumnMutation = nil
        pending?()
    }
    func editorCancelCSVMutation() {}
    func editorLineLocation(at byteOffset: Int64) -> EditorLineLocation {
        EditorLineLocation(lineNumber: 1, lineStartByteOffset: 0)
    }
    func editorDidCommitEdit(replaced range: Range<Int64>, insertedByteCount: Int64) {
        commitCount += 1
        onCommit?()
    }
    func editorSelectionDidChange(byteRange: Range<Int64>, line: Int64, column: Int) {}
    func editorDidLoadViewport(byteRange: Range<Int64>) {}
    func editorDidExpose(byteRange: Range<Int64>) {}
    func editorDidDiscoverStructure(
        folds: [SyntaxFoldRange],
        viewportData: Data,
        viewportBaseOffset: Int64
    ) {}
    func editorDidFail(_ error: Error) { lastError = error }
}
#endif
