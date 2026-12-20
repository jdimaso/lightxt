#if LIGHTXT_STANDALONE_STRUCTURE_QA
import AppKit
import Foundation

// Minimal declarations used only when the production structured-view sources
// are compiled as this standalone AppKit QA executable.
enum SyntaxFileType { case plainText, json, jsonLines, markdown, sql, xml, csv, yaml, parquet }
enum SyntaxFoldKind: String { case object, array, element, mapping, sequence, scalar, comment }
struct SyntaxByteRange: Hashable {
    let start: Int
    let length: Int
    init(start: Int, length: Int) {
        self.start = start
        self.length = length
    }
    var end: Int { start + length }
}
struct SyntaxFoldRange: Hashable {
    let range: SyntaxByteRange
    let headerRange: SyntaxByteRange
    let contentRange: SyntaxByteRange
    let kind: SyntaxFoldKind
    let depth: Int
}
struct SearchMatch: Sendable, Equatable {
    let byteRange: Range<Int64>
}

final class CancellationToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }
}

final class DocumentSnapshot: @unchecked Sendable {
    private let data: Data
    private let lock = NSLock()
    private(set) var byteCount: Int64
    private var recordedRanges: [Range<Int64>] = []

    init(_ data: Data) {
        self.data = data
        byteCount = Int64(data.count)
    }

    func data(in range: Range<Int64>) throws -> Data {
        lock.lock()
        recordedRanges.append(range)
        lock.unlock()
        return data.subdata(in: Int(range.lowerBound)..<Int(range.upperBound))
    }

    var readRanges: [Range<Int64>] {
        lock.lock()
        defer { lock.unlock() }
        return recordedRanges
    }
}

@MainActor
final class HeaderIconButton: NSView {
    var onActivate: (() -> Void)?
    init(symbolName: String, accessibilityLabel: String) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(accessibilityLabel)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 32),
            heightAnchor.constraint(equalToConstant: 32),
        ])
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}

@main
@MainActor
struct StructuredViewRuntimeQA {
    static func main() throws {
        guard CommandLine.arguments.count == 2 else { throw QAError.usage }
        _ = NSApplication.shared
        let savedReadingSize = UserDefaults.standard.object(forKey: "LighTxt.jsonReadingFontSize")
        UserDefaults.standard.removeObject(forKey: "LighTxt.jsonReadingFontSize")
        defer {
            if let savedReadingSize { UserDefaults.standard.set(savedReadingSize, forKey: "LighTxt.jsonReadingFontSize") }
            else { UserDefaults.standard.removeObject(forKey: "LighTxt.jsonReadingFontSize") }
        }
        let output = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

        try assertFindOnlyLayoutAtMinimumWidth()
        try assertReplacementTextIsVerticallyCentered()
        try assertFindDebounceAndActionFlush()
        let sourceResult = try assertSourceFaithfulUnicodeHighlight()
        try assertLongSearchResultEllipsizes()
        try assertBoundedAndCancellablePreviewReads()
        try assertStructureInteractionsAndZoom()
        try assertJSONLinkClicks()
        try assertIndependentNavigationTabs(sourceResult)
        try renderReadableJSON(appearance: .aqua, to: output.appendingPathComponent("json-readability-light.png"))
        try renderReadableJSON(appearance: .darkAqua, to: output.appendingPathComponent("json-readability-dark.png"))
        try assertYAMLOffViewportParity(sourceResult: sourceResult)
        try renderSearchResults(sourceResult, appearance: .aqua, to: output.appendingPathComponent("structured-search-light.png"))
        try renderSearchResults(sourceResult, appearance: .darkAqua, to: output.appendingPathComponent("structured-search-dark.png"))

        print(
            "Structured View runtime QA passed: find-only 1000pt layout, exact Unicode source highlight, "
                + "bounded/cancellable previews, single-expand/double-collapse, click and Command-click web links, 15–28pt zoom with fitting rows, "
                + "YAML off-viewport search navigation, JSON row layout and contrast in both appearances, and accessibility labels."
        )
    }

    private static func assertFindOnlyLayoutAtMinimumWidth() throws {
        let bar = FindBarView(frame: NSRect(x: 0, y: 0, width: 1_000, height: 56))
        bar.presentation = .findOnly
        let window = host(bar, size: bar.frame.size, appearance: .aqua)
        defer { window.close() }
        settle(window)

        guard bar.preferredHeight == 56,
              bar.qaSecondRowIsHidden,
              !bar.qaReplaceControlsAreEnabled else {
            throw QAError.failed("View mode did not produce a one-row Find-only bar")
        }
        guard bar.qaSearchFieldFrame.width >= 180,
              bar.bounds.contains(bar.qaSearchFieldFrame) else {
            throw QAError.failed("Find query field clipped at the 1000pt minimum width: \(bar.qaSearchFieldFrame)")
        }
        let frames = bar.qaFirstRowControlFrames.sorted { $0.minX < $1.minX }
        guard frames.allSatisfy({ bar.bounds.insetBy(dx: -0.5, dy: -0.5).contains($0) }) else {
            throw QAError.failed("A Find-only control escaped the 1000pt bar: \(frames)")
        }
        guard zip(frames, frames.dropFirst()).allSatisfy({ $0.maxX <= $1.minX + 0.5 }) else {
            throw QAError.failed("Find-only controls overlap at 1000pt: \(frames)")
        }
        guard Set(bar.qaVisibleActionLabels) == ["Previous match", "Next match", "Find all"] else {
            throw QAError.failed("View Find exposed Replace actions: \(bar.qaVisibleActionLabels)")
        }

        bar.frame.size.height = 104
        bar.presentation = .findAndReplace
        settle(window)
        guard !bar.qaSecondRowIsHidden, bar.qaReplaceControlsAreEnabled,
              bar.preferredHeight == 104 else {
            throw QAError.failed("Edit mode did not restore the two-row Find and Replace UI")
        }
    }

    private static func assertReplacementTextIsVerticallyCentered() throws {
        let bar = FindBarView(frame: NSRect(x: 0, y: 0, width: 1_000, height: 104))
        bar.presentation = .findAndReplace
        let window = host(bar, size: bar.frame.size, appearance: .aqua)
        defer { window.close() }
        settle(window)
        let bounds = bar.qaReplacementFieldBounds
        let drawing = bar.qaReplacementTextDrawingRect
        guard !drawing.isEmpty, abs(bounds.midY - drawing.midY) <= 1 else {
            throw QAError.failed(
                "Replacement text was not vertically centered: field \(bounds), text \(drawing)"
            )
        }
    }

    private static func assertFindDebounceAndActionFlush() throws {
        let bar = FindBarView(frame: NSRect(x: 0, y: 0, width: 1_000, height: 104))
        let spy = FindBarSpy()
        bar.findDelegate = spy
        let window = host(bar, size: bar.frame.size, appearance: .aqua)
        defer { window.close() }

        bar.qaTypeQuery("E")
        bar.qaTypeQuery("Em")
        bar.qaTypeQuery("Empire")
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.18))
        guard spy.events.isEmpty, spy.willChangeCount == 3 else {
            throw QAError.failed(
                "Find did not cancel stale work immediately while preserving its typing debounce: \(spy.events), cancellations=\(spy.willChangeCount)"
            )
        }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.18))
        guard spy.events == ["query:Empire"] else {
            throw QAError.failed("Find did not debounce rapid typing to the final query: \(spy.events)")
        }

        spy.events.removeAll()
        bar.qaTypeQuery("Empire Blue")
        bar.qaActivateNext()
        guard spy.events == ["query:Empire Blue", "next:false"] else {
            throw QAError.failed("Find Next used a stale debounced query: \(spy.events)")
        }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.34))
        guard spy.events.count == 2 else {
            throw QAError.failed("A flushed Find query was delivered twice: \(spy.events)")
        }

        spy.events.removeAll()
        bar.qaTypeQuery("must not escape")
        bar.qaActivateClose()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.34))
        guard spy.events == ["close"] else {
            throw QAError.failed("Closing Find delivered a pending query: \(spy.events)")
        }
    }

    private static func assertSourceFaithfulUnicodeHighlight() throws -> StructureSearchResult {
        let source = #"{"note":"before 🚀 café \u00E9 after"}"#
        let bytes = Data(source.utf8)
        let needle = Data("🚀 café".utf8)
        guard let localRange = bytes.range(of: needle) else {
            throw QAError.failed("Unicode QA fixture is invalid")
        }
        let match = SearchMatch(
            byteRange: Int64(localRange.lowerBound)..<Int64(localRange.upperBound)
        )
        guard let result = StructureSearchResultBuilder.build(
            snapshot: DocumentSnapshot(bytes),
            matches: [match]
        ).first else {
            throw QAError.failed("No source preview was built for the Unicode match")
        }
        let highlighted = (result.text as NSString).substring(
            with: NSRange(
                location: result.highlightUTF16Range.lowerBound,
                length: result.highlightUTF16Range.count
            )
        )
        guard highlighted == "🚀 café",
              result.highlightUTF16Range.count == (highlighted as NSString).length else {
            throw QAError.failed(
                "UTF-8 bytes did not map to the exact displayed UTF-16 match: \(highlighted) / \(result.highlightUTF16Range)"
            )
        }
        return result
    }

    private static func assertLongSearchResultEllipsizes() throws {
        let source = "heading\n" + String(repeating: "a", count: 100)
            + "Empire" + String(repeating: "b", count: 300) + "\n"
        let bytes = Data(source.utf8)
        guard let found = bytes.range(of: Data("Empire".utf8)),
              let result = StructureSearchResultBuilder.build(
                  snapshot: DocumentSnapshot(bytes),
                  matches: [SearchMatch(
                      byteRange: Int64(found.lowerBound)..<Int64(found.upperBound)
                  )]
              ).first else {
            throw QAError.failed("Long Find Results fixture could not be built")
        }
        guard result.text.hasPrefix("…"), result.text.hasSuffix("…") else {
            throw QAError.failed("Bounded Find context omitted its ellipses: \(result.text)")
        }

        let view = StructureSidebarView(frame: NSRect(x: 0, y: 0, width: 340, height: 180))
        let window = host(view, size: view.frame.size, appearance: .aqua)
        defer { window.close() }
        view.updateSearchResults([result], total: 1, truncated: false)
        settle(window)
        let identifier = "search:\(result.match.byteRange.lowerBound):\(result.match.byteRange.upperBound):0"
        guard let layout = view.qaSearchRowLayout(identifier: identifier),
              layout.usesSingleLineLabels,
              layout.bounds.insetBy(dx: -0.5, dy: -0.5).contains(layout.title),
              layout.bounds.insetBy(dx: -0.5, dy: -0.5).contains(layout.subtitle),
              layout.title.intersection(layout.subtitle).isEmpty else {
            throw QAError.failed("A long Find result wrapped or escaped its fixed row")
        }
        guard view.qaScope == "1 match" else {
            throw QAError.failed("Find Results did not use singular match grammar: \(view.qaScope)")
        }

        let csvResult = StructureSearchResult(
            match: result.match,
            text: result.text,
            highlightUTF16Range: result.highlightUTF16Range,
            csvRecord: 41
        )
        view.updateSearchResults(
            [csvResult],
            total: 100,
            truncated: true,
            totalIsExact: false
        )
        settle(window)
        guard view.qaCollapseAllButtonIsHidden,
              view.qaSubtitle(atRow: 0)?.hasPrefix("Row 42  ·  Match 1") == true,
              view.qaScope == "Showing first 1 matches  ·  Find All to count" else {
            throw QAError.failed(
                "CSV Find Results retained structure-only controls or omitted row/partial metadata"
            )
        }

        let csvHeaderResult = StructureSearchResult(
            match: result.match,
            text: result.text,
            highlightUTF16Range: result.highlightUTF16Range,
            csvRecord: 0,
            csvIsHeader: true
        )
        view.updateSearchResults([csvHeaderResult], total: 1, truncated: false)
        guard view.qaSubtitle(atRow: 0)?.hasPrefix("Header  ·  Match 1") == true else {
            throw QAError.failed("A CSV header match was mislabeled as a filtered data row")
        }
    }

    private static func assertBoundedAndCancellablePreviewReads() throws {
        let source = Data(repeating: 0x61, count: 4 << 20)
        let snapshot = DocumentSnapshot(source)
        let largeRegexMatch = SearchMatch(byteRange: 128..<Int64((3 << 20) + 128))
        let result = StructureSearchResultBuilder.build(
            snapshot: snapshot,
            matches: [largeRegexMatch]
        )
        guard result.count == 1,
              snapshot.readRanges.count == 3,
              snapshot.readRanges.map(\.count).max() ?? 0 <= 2 << 10 else {
            throw QAError.failed("A large regex match caused an unbounded source-preview read: \(snapshot.readRanges)")
        }

        let cancelledSnapshot = DocumentSnapshot(source)
        let cancellation = CancellationToken()
        cancellation.cancel()
        let cancelled = StructureSearchResultBuilder.build(
            snapshot: cancelledSnapshot,
            matches: Array(repeating: largeRegexMatch, count: 20_000),
            cancellation: cancellation
        )
        guard cancelled.isEmpty, cancelledSnapshot.readRanges.isEmpty else {
            throw QAError.failed("A stale Find All preview ignored cancellation")
        }
    }

    private static func assertStructureInteractionsAndZoom() throws {
        let child = StructureSidebarNode(
            identifier: "json-child",
            title: "child",
            subtitle: "String",
            range: 8..<15,
            kind: .scalar
        )
        let root = StructureSidebarNode(
            identifier: "json-root",
            title: "Root object",
            subtitle: "Object · 1 member",
            range: 0..<32,
            kind: .object,
            children: [child]
        )
        let scalar = StructureSidebarNode(
            identifier: "json-scalar",
            title: "version",
            subtitle: "String",
            range: 33..<40,
            kind: .scalar
        )
        let view = StructureSidebarView(frame: NSRect(x: 0, y: 0, width: 1_000, height: 620))
        view.presentation = .fullWorkspace
        let window = host(view, size: view.frame.size, appearance: .aqua)
        defer { window.close() }
        view.applyTreeSnapshot([root, scalar], title: "JSON Explorer", preservingExpansion: false)
        settle(window)

        guard !view.qaIsExpanded(identifier: "json-root") else {
            throw QAError.failed("Two-root JSON fixture should begin collapsed")
        }
        view.qaPerformRowGesture(identifier: "json-root", clickCount: 1)
        guard view.qaIsExpanded(identifier: "json-root") else {
            throw QAError.failed("A single container-row click did not expand JSON")
        }
        view.qaPerformRowGesture(identifier: "json-root", clickCount: 2)
        guard !view.qaIsExpanded(identifier: "json-root") else {
            throw QAError.failed("A double container-row click did not collapse JSON")
        }
        view.qaPerformRowGesture(identifier: "json-scalar", clickCount: 1)
        guard !view.qaIsExpanded(identifier: "json-scalar") else {
            throw QAError.failed("A scalar row became expandable")
        }
        view.appendChildren(
            of: "json-root",
            page: [StructureSidebarNode(
                identifier: "late-child",
                title: "late",
                subtitle: "String",
                range: 16..<20,
                kind: .scalar
            )],
            continuation: nil,
            final: true
        )
        guard !view.qaIsExpanded(identifier: "json-root") else {
            throw QAError.failed("Late child publication reopened a double-collapsed JSON row")
        }

        guard view.qaFullWorkspaceFontSize == 15 else {
            throw QAError.failed("Structured View did not default to the larger 15pt font")
        }
        let existingSearchContext = StructureSidebarView(frame: view.frame)
        existingSearchContext.presentation = .fullWorkspace
        for _ in 0..<20 { view.changeFullWorkspaceFontSize(by: 1) }
        guard view.qaFullWorkspaceFontSize == 28, view.qaRowHeight >= 66 else {
            throw QAError.failed("Maximum structured zoom clips its two-line rows: \(view.qaRowHeight)")
        }
        guard existingSearchContext.qaFullWorkspaceFontSize == 28,
              existingSearchContext.qaRowHeight == view.qaRowHeight else {
            throw QAError.failed("Structured zoom did not update an existing search-context view")
        }
        for _ in 0..<30 { view.changeFullWorkspaceFontSize(by: -1) }
        guard view.qaFullWorkspaceFontSize == 11 else {
            throw QAError.failed("Structured zoom-out did not honor its readable lower bound")
        }
        view.resetFullWorkspaceFontSize()
        guard view.qaFullWorkspaceFontSize == 15 else {
            throw QAError.failed("Structured zoom reset did not restore the 15pt default")
        }
        existingSearchContext.changeFullWorkspaceFontSize(by: 1)
        guard view.qaFullWorkspaceFontSize == 16 else {
            throw QAError.failed("Search-context zoom did not synchronize back to the outline")
        }
        view.resetFullWorkspaceFontSize()
    }

    private static func assertYAMLOffViewportParity(
        sourceResult: StructureSearchResult
    ) throws {
        let base = 2_000_000
        let yaml = Data("claims:\n  - id: 2026\n    state: open\n".utf8)
        let folds = [
            SyntaxFoldRange(
                range: SyntaxByteRange(start: base, length: yaml.count),
                headerRange: SyntaxByteRange(start: base, length: 7),
                contentRange: SyntaxByteRange(start: base + 7, length: yaml.count - 7),
                kind: .mapping,
                depth: 0
            ),
            SyntaxFoldRange(
                range: SyntaxByteRange(start: base + 8, length: yaml.count - 8),
                headerRange: SyntaxByteRange(start: base + 8, length: 10),
                contentRange: SyntaxByteRange(start: base + 18, length: yaml.count - 18),
                kind: .sequence,
                depth: 1
            ),
        ]
        let view = StructureSidebarView(frame: NSRect(x: 0, y: 0, width: 1_000, height: 620))
        view.presentation = .fullWorkspace
        let delegate = RevealSpy()
        view.delegate = delegate
        let window = host(view, size: view.frame.size, appearance: .aqua)
        defer { window.close() }
        view.update(folds: folds, viewportData: yaml, viewportBaseOffset: Int64(base), fileType: .yaml)
        settle(window)
        guard view.qaTitle == "Document Structure", view.qaScope.contains("groups") else {
            throw QAError.failed("YAML did not use the structured View adapter")
        }

        let farMatch = StructureSearchResult(
            match: SearchMatch(byteRange: 9_000_100..<9_000_109),
            text: sourceResult.text,
            highlightUTF16Range: sourceResult.highlightUTF16Range
        )
        view.updateSearchResults([farMatch], total: 1, truncated: false, title: "YAML Explorer")
        settle(window)
        guard view.qaSelectedRange == nil, delegate.activationCount == 0 else {
            throw QAError.failed("Find All selected/activated a result before user input")
        }
        view.selectSearchResult(matching: farMatch.match.byteRange)
        settle(window)
        guard view.qaSelectedRange == farMatch.match.byteRange,
              delegate.lastRange == farMatch.match.byteRange,
              delegate.activationCount == 1,
              view.qaTitle == "YAML Explorer" else {
            throw QAError.failed("An off-viewport YAML match was not selected/revealed in View")
        }

        // This is the same bounded restoration used when Find closes.
        view.update(folds: folds, viewportData: yaml, viewportBaseOffset: Int64(base), fileType: .yaml)
        guard view.qaTitle == "Document Structure", !view.qaScope.contains("matches") else {
            throw QAError.failed("Closing YAML Find would strand the Find Results list")
        }
    }

    private static func assertIndependentNavigationTabs(_ result: StructureSearchResult) throws {
        let outline = StructureSidebarView()
        let results = StructureSidebarView()
        let navigation = DocumentNavigationView(outline: outline, results: results)
        let window = host(navigation, size: NSSize(width: 700, height: 500), appearance: .aqua)
        defer { window.close() }
        let child = StructureSidebarNode(identifier: "kept-child", title: "name", subtitle: "value", range: 10..<20, kind: .scalar)
        let root = StructureSidebarNode(identifier: "kept-root", title: "record", subtitle: "Object", range: 0..<30, kind: .object, children: [child])
        outline.applyTreeSnapshot([root], title: "Outline", preservingExpansion: false)
        outline.revealNode(withIdentifier: child.identifier)
        results.updateSearchResults([result], total: 1, truncated: false)
        navigation.setResultCount(1, exact: true)
        settle(window)
        let selectedOutline = outline.qaSelectedRange
        navigation.qaSelectResults(true)
        results.selectSearchResult(matching: result.match.byteRange)
        settle(window)
        navigation.qaSelectResults(false)
        guard outline.qaIsExpanded(identifier: root.identifier), outline.qaSelectedRange == selectedOutline,
              results.qaSelectedRange == result.match.byteRange, !outline.isHidden, results.isHidden else {
            throw QAError.failed("Switching search tabs lost outline or result navigation state")
        }
        navigation.qaSelectResults(true)
        guard outline.isHidden, !results.isHidden, navigation.qaResultTitle == "Results (1)" else {
            throw QAError.failed("Results tab did not preserve its count and selection")
        }
        navigation.setOutlineAvailable(false)
        navigation.showsResults = false
        guard navigation.showsResults, outline.isHidden, !results.isHidden else {
            throw QAError.failed("Navigation selected an unavailable Outline tab")
        }
    }

    private static func assertJSONLinkClicks() throws {
        let destination = "https://example.org/export?sig=" + String(repeating: "a", count: 700)
        let display = String(destination.prefix(180))
        let links = JSONWebLink.links(in: destination).compactMap { $0.inQuotedText(display) }
        let node = StructureSidebarNode(identifier: "export", title: "export_url",
            subtitle: "String", valueText: "“\(display)…”", valueType: "String", webLinks: links,
            range: 10..<750, kind: .scalar)
        for width: CGFloat in [900, 460] {
            let tree = StructureSidebarView()
            tree.presentation = .fullWorkspace
            let window = host(tree, size: NSSize(width: width, height: 400), appearance: .aqua)
            defer { window.close() }
            tree.applyTreeSnapshot([node], title: "JSON Explorer", preservingExpansion: false)
            settle(window)
            guard let outline = recursiveSubviews(of: tree).compactMap({ $0 as? NSOutlineView }).first else {
                throw QAError.failed("Missing link outline")
            }
            let fields = try jsonFields(for: node, in: outline)
            guard let label = fields.value as? JSONLinkLabel,
                  label.attributedStringValue.attribute(.underlineStyle, at: 2, effectiveRange: nil) != nil else {
                throw QAError.failed("JSON link was not marked in the value label")
            }
            var opened: [String] = []
            label.openURL = { opened.append($0.absoluteString); return true }
            let point = label.convert(NSPoint(x: 34, y: label.bounds.midY), to: nil)
            let key = fields.key.convert(NSPoint(x: 5, y: fields.key.bounds.midY), to: nil)
            guard label.link(atWindowPoint: key) == nil,
                  label.link(atWindowPoint: point)?.absoluteString == destination else {
                throw QAError.failed("Link hit target missed the value or included the field name")
            }
            for modifiers: NSEvent.ModifierFlags in [[], .command] {
                guard let event = NSEvent.mouseEvent(with: .leftMouseDown, location: point,
                    modifierFlags: modifiers, timestamp: 1, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1) else {
                    throw QAError.failed("Could not exercise the JSON outline mouse handler")
                }
                outline.mouseDown(with: event)
            }
            guard opened == [destination, destination] else {
                throw QAError.failed("Click and Command-click must each open the complete URL once")
            }
            label.stringValue = "ordinary text"
            label.setWebLinks([])
            guard label.link(atWindowPoint: point) == nil,
                  label.attributedStringValue.attribute(.link, at: 2, effectiveRange: nil) == nil else {
                throw QAError.failed("A reused JSON cell retained a stale destination")
            }
        }
    }

    private static func renderReadableJSON(appearance: NSAppearance.Name, to url: URL) throws {
        let tree = StructureSidebarView()
        tree.presentation = .fullWorkspace
        let nodes = [
            StructureSidebarNode(identifier: "name", title: "display_name", subtitle: "String · Ada Lovelace", valueText: "“Ada Lovelace”", valueType: "String", range: 10..<35, kind: .scalar),
            StructureSidebarNode(identifier: "balance", title: "balance", subtitle: "Number · 12345.67", valueText: "12345.67", valueType: "Number", range: 36..<48, kind: .scalar),
            StructureSidebarNode(identifier: "active", title: "active", subtitle: "Boolean · true", valueText: "true", valueType: "Boolean", range: 49..<53, kind: .scalar),
            StructureSidebarNode(identifier: "missing", title: "archived_at", subtitle: "Null", valueText: "null", valueType: "Null", range: 54..<58, kind: .scalar),
        ]
        let root = StructureSidebarNode(identifier: "profile", title: "profile", subtitle: "Object · 4 items", valueText: "4 items", valueType: "Object", range: 0..<100, kind: .object, children: nodes)
        let navigation = DocumentNavigationView(outline: tree, results: StructureSidebarView())
        let window = host(navigation, size: NSSize(width: 900, height: 520), appearance: appearance)
        defer { window.close() }
        tree.applyTreeSnapshot([root], title: "JSON Explorer", preservingExpansion: false)
        tree.revealNode(withIdentifier: "name")
        settle(window)
        try capture(navigation, to: url)
        guard let outline = recursiveSubviews(of: tree).compactMap({ $0 as? NSOutlineView }).first,
              tree.qaSelectedRange == nodes[0].range else {
            throw QAError.failed("Could not inspect the selected JSON member")
        }

        // Sample the empty end of the physical rows, clear of text and badges.
        func rowSurface(_ row: Int) throws -> NSColor {
            let rect = outline.rect(ofRow: row)
            let sample = outline.convert(NSRect(x: rect.maxX - 25, y: rect.midY, width: 2, height: 2), to: navigation)
            guard let bitmap = navigation.bitmapImageRepForCachingDisplay(in: sample) else {
                throw QAError.failed("Could not allocate JSON row sample")
            }
            navigation.cacheDisplay(in: sample, to: bitmap)
            guard let color = bitmap.colorAt(x: 0, y: 0)?.usingColorSpace(.sRGB), color.alphaComponent > 0.99 else {
                throw QAError.failed("Could not read an opaque JSON row surface in \(appearance.rawValue)")
            }
            return color
        }
        let canvas = try rowSurface(outline.row(forItem: nodes[1]))
        let selected = try rowSurface(outline.selectedRow)
        let isLight = appearance == .aqua
        guard isLight ? canvas.brightnessComponent >= 0.99 : canvas.brightnessComponent <= 0.22,
              canvas.saturationComponent <= 0.06 else {
            throw QAError.failed("Unexpected JSON canvas \(canvas) in \(appearance.rawValue)")
        }
        let selectionDifference = max(abs(canvas.redComponent - selected.redComponent),
                                      abs(canvas.greenComponent - selected.greenComponent),
                                      abs(canvas.blueComponent - selected.blueComponent))
        guard selectionDifference > 0.04 else {
            throw QAError.failed("JSON selection was indistinguishable from its canvas in \(appearance.rawValue)")
        }

        for node in nodes {
            let row = outline.row(forItem: node)
            let fields = try jsonFields(for: node, in: outline)
            let rowRect = outline.rect(ofRow: row)
            let keyRect = fields.key.convert(fields.key.bounds, to: outline)
            let valueRect = fields.value.convert(fields.value.bounds, to: outline)
            guard let keyFont = fields.key.font, fields.value.font?.pointSize == keyFont.pointSize,
                  keyFont.pointSize >= 15, rowRect.height <= keyFont.pointSize * 2.2,
                  abs(keyRect.midY - valueRect.midY) < 4, keyRect.maxX <= valueRect.minX + 1,
                  rowRect.contains(keyRect), rowRect.contains(valueRect) else {
                throw QAError.failed("Wide JSON row \(node.title) did not fit its key and value side by side: \(rowRect), \(keyRect), \(valueRect)")
            }
            guard let keyColor = fields.key.textColor?.usingColorSpace(.sRGB),
                  let valueColor = fields.value.textColor?.usingColorSpace(.sRGB) else {
                throw QAError.failed("Missing JSON foreground colors for \(node.title)")
            }
            let surface = row == outline.selectedRow ? selected : canvas
            let keyContrast = contrast(keyColor, on: surface)
            let valueContrast = contrast(valueColor, on: surface)
            guard keyColor.saturationComponent <= 0.12, keyContrast >= 4.5,
                  valueContrast >= keyContrast + 1 else {
                throw QAError.failed("JSON \(node.title) contrast for key/value: \(keyContrast)/\(valueContrast), key \(keyColor), on \(surface) in \(appearance.rawValue)")
            }
        }
        window.setContentSize(NSSize(width: 460, height: 520))
        settle(window)
        let fields = try jsonFields(for: nodes[0], in: outline)
        let keyRect = fields.key.convert(fields.key.bounds, to: outline)
        let valueRect = fields.value.convert(fields.value.bounds, to: outline)
        let rowRect = outline.rect(ofRow: outline.row(forItem: nodes[0]))
        guard outline.isItemExpanded(root), tree.qaSelectedRange == nodes[0].range,
              abs(keyRect.midY - valueRect.midY) >= keyRect.height * 0.75,
              rowRect.contains(keyRect), rowRect.contains(valueRect) else {
            throw QAError.failed("Narrow JSON row: selection \(String(describing: tree.qaSelectedRange)), expanded \(outline.isItemExpanded(root)), row/key/value \(rowRect) / \(keyRect) / \(valueRect)")
        }
        window.setContentSize(NSSize(width: 900, height: 520))
        tree.changeFullWorkspaceFontSize(by: 13)
        defer { tree.resetFullWorkspaceFontSize() }
        settle(window)
        let zoomed = try jsonFields(for: nodes[0], in: outline)
        let zoomedRow = outline.rect(ofRow: outline.row(forItem: nodes[0]))
        let zoomedKey = zoomed.key.convert(zoomed.key.bounds, to: outline)
        let zoomedValue = zoomed.value.convert(zoomed.value.bounds, to: outline)
        guard outline.isItemExpanded(root), tree.qaSelectedRange == nodes[0].range,
              zoomed.key.font?.pointSize == 28, zoomed.value.font?.pointSize == 28,
              abs(zoomedKey.midY - zoomedValue.midY) < 4,
              zoomedRow.contains(zoomedKey), zoomedRow.contains(zoomedValue) else {
            throw QAError.failed("Zoomed inline JSON row lost its selection, expansion, or fitting layout")
        }
    }

    private static func jsonFields(
        for node: StructureSidebarNode, in outline: NSOutlineView
    ) throws -> (key: NSTextField, value: NSTextField) {
        let row = outline.row(forItem: node)
        guard row >= 0, let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: true) else {
            throw QAError.failed("Could not locate JSON row for \(node.title)")
        }
        let fields = recursiveSubviews(of: cell).compactMap { $0 as? NSTextField }
        guard let key = fields.first(where: { $0.stringValue == node.title || $0.stringValue == node.title + ":" }),
              let value = fields.first(where: { $0.stringValue == node.valueText }) else {
            throw QAError.failed("Could not locate key and value labels for \(node.title)")
        }
        return (key, value)
    }

    /// Relative luminance contrast after compositing the text onto its actual AppKit row.
    private static func contrast(_ text: NSColor, on surface: NSColor) -> CGFloat {
        func linear(_ channel: CGFloat) -> CGFloat {
            channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        func luminance(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat) -> CGFloat {
            0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
        }
        let alpha = text.alphaComponent
        let foreground = luminance(
            alpha * text.redComponent + (1 - alpha) * surface.redComponent,
            alpha * text.greenComponent + (1 - alpha) * surface.greenComponent,
            alpha * text.blueComponent + (1 - alpha) * surface.blueComponent
        )
        let background = luminance(surface.redComponent, surface.greenComponent, surface.blueComponent)
        return (max(foreground, background) + 0.05) / (min(foreground, background) + 0.05)
    }

    private static func renderSearchResults(
        _ result: StructureSearchResult,
        appearance: NSAppearance.Name,
        to url: URL
    ) throws {
        let view = StructureSidebarView(frame: NSRect(x: 0, y: 0, width: 1_000, height: 260))
        view.presentation = .fullWorkspace
        let window = host(view, size: view.frame.size, appearance: appearance)
        defer { window.close() }
        view.updateSearchResults([result], total: 1, truncated: false, title: "JSON Explorer")
        view.selectSearchResult(matching: result.match.byteRange)
        settle(window)

        let identifier = "search:\(result.match.byteRange.lowerBound):\(result.match.byteRange.upperBound):0"
        guard let title = view.qaAttributedTitle(identifier: identifier) else {
            throw QAError.failed("Search result row did not render")
        }
        let highlight = NSRange(
            location: result.highlightUTF16Range.lowerBound,
            length: result.highlightUTF16Range.count
        )
        guard title.attribute(.backgroundColor, at: highlight.location, effectiveRange: nil) is NSColor,
              view.qaToolTip(identifier: identifier)?.contains("🚀 café") == true else {
            throw QAError.failed("Exact match emphasis or full source tooltip was missing in \(appearance.rawValue)")
        }
        let accessibility = recursiveSubviews(of: view)
            .compactMap { $0.accessibilityLabel() }
        guard accessibility.contains(where: { $0.contains("Search match") }) else {
            throw QAError.failed("Search result lacked an accessibility label in \(appearance.rawValue)")
        }
        try capture(view, to: url)
    }

    private static func host(
        _ view: NSView,
        size: NSSize,
        appearance: NSAppearance.Name
    ) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.appearance = NSAppearance(named: appearance)
        window.contentView = view
        window.orderFrontRegardless()
        return window
    }

    private static func settle(_ window: NSWindow) {
        window.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        window.contentView?.layoutSubtreeIfNeeded()
    }

    private static func capture(_ view: NSView, to url: URL) throws {
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            throw QAError.failed("Could not allocate structured-view capture")
        }
        view.cacheDisplay(in: view.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else {
            throw QAError.failed("Could not encode structured-view capture")
        }
        try png.write(to: url, options: .atomic)
    }

    private static func recursiveSubviews(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(recursiveSubviews)
    }
}

@MainActor
private final class FindBarSpy: FindBarViewDelegate {
    var events: [String] = []
    var willChangeCount = 0

    func findBarSearchWillChange(_ findBar: FindBarView) {
        willChangeCount += 1
    }

    func findBar(
        _ findBar: FindBarView,
        queryDidChange query: String,
        regularExpression: Bool,
        caseSensitive: Bool,
        wholeWords: Bool
    ) {
        events.append("query:\(query)")
    }

    func findBarFindNext(_ findBar: FindBarView, backwards: Bool) {
        events.append("next:\(backwards)")
    }

    func findBarFindAll(_ findBar: FindBarView) { events.append("all") }
    func findBarReplaceCurrent(_ findBar: FindBarView, replacement: String) {
        events.append("replace:\(replacement)")
    }
    func findBarReplaceAll(_ findBar: FindBarView, replacement: String) {
        events.append("replace-all:\(replacement)")
    }
    func findBarDidRequestClose(_ findBar: FindBarView) { events.append("close") }
}

@MainActor
private final class RevealSpy: StructureSidebarDelegate {
    var lastRange: Range<Int64>?
    var activationCount = 0
    func structureSidebar(_ sidebar: StructureSidebarView, revealByteRange range: Range<Int64>) {
        activationCount += 1
        lastRange = range
    }
}

private enum QAError: Error, CustomStringConvertible {
    case usage
    case failed(String)
    var description: String {
        switch self {
        case .usage: "Usage: structured-view-qa <capture-directory>"
        case .failed(let message): message
        }
    }
}
#endif
