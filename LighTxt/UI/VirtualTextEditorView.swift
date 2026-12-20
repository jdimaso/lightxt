import AppKit

struct EditorLineLocation: Sendable {
    let lineNumber: Int64
    let lineStartByteOffset: Int64
}

/// Immutable, bounded bytes currently materialized by the virtual editor.
/// Consumers may render this snapshot but must never treat it as an edit.
struct EditorViewportPresentationSnapshot: Sendable {
    let data: Data
    let byteRange: Range<Int64>
    let documentByteCount: Int64
    let leadingContext: Data
    let leadingContextStartByteOffset: Int64
}

@MainActor
protocol VirtualTextEditorDelegate: AnyObject {
    var editorDocumentByteCount: Int64 { get }
    var editorSyntaxFileType: SyntaxFileType { get }
    var editorCSVDelimiter: UInt8 { get }
    var editorAllowsTextMutation: Bool { get }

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

extension VirtualTextEditorDelegate {
    var editorCSVDelimiter: UInt8 { 0x2C }
    var editorAllowsTextMutation: Bool { true }
}

private final class ViewportSyntaxCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
}

private enum ViewportDecorationKind: Sendable {
    case semantic(SyntaxSemanticKind)
    case diagnostic(message: String)
}

private struct ViewportDecoration: Sendable {
    let utf16Location: Int
    let utf16Length: Int
    let kind: ViewportDecorationKind
}

private struct ViewportSyntaxInput: Sendable {
    let generation: UInt64
    let data: Data
    let decoder: ViewportUTF8Map
    let snapshot: DocumentSnapshot
    let baseByteOffset: Int64
    let visibleRange: Range<Int64>
    let documentByteCount: Int64
    let fileType: SyntaxFileType
    let limits: SyntaxLimits
    let highlightMatchingBrackets: Bool
}

private struct ViewportSyntaxOutput: Sendable {
    let generation: UInt64
    let viewportData: Data
    let baseByteOffset: Int64
    let highlightedRange: Range<Int64>
    let decorations: [ViewportDecoration]
    let folds: [SyntaxFoldRange]
    let bracketPairs: [Range<Int>]
}

/// Syntax parsing is intentionally serialized. Cancelling an obsolete token
/// makes queued work disappear immediately while bounding active CPU work to a
/// single 512 KiB viewport.
private enum ViewportSyntaxWorker {
    static let queue = DispatchQueue(
        label: "app.lightxt.viewport-syntax",
        qos: .userInitiated,
        autoreleaseFrequency: .workItem
    )

    static func analyze(
        _ input: ViewportSyntaxInput,
        cancellation: ViewportSyntaxCancellation
    ) -> ViewportSyntaxOutput? {
        guard !cancellation.isCancelled else { return nil }

        // A viewport can begin inside a string, comment, fenced block, XML
        // tag, CSV field, or YAML scalar. Derive bounded continuation state
        // from the immediately preceding file-backed bytes instead of
        // pretending every random viewport starts in neutral syntax.
        let contextByteCount = Int64(input.limits.maximumTokenBytes)
        let contextStart = max(0, input.baseByteOffset - contextByteCount)
        var initialState = SyntaxLexicalState.neutral
        if contextStart < input.baseByteOffset {
            guard let context = try? input.snapshot.data(in: contextStart..<input.baseByteOffset),
                  !cancellation.isCancelled else { return nil }
            let stateOnlyLimits = SyntaxLimits(
                maximumSpans: 0,
                maximumDiagnostics: 0,
                maximumFoldRanges: 0,
                maximumNestingDepth: input.limits.maximumNestingDepth,
                maximumTokenBytes: input.limits.maximumTokenBytes,
                minimumFoldByteCount: input.limits.minimumFoldByteCount,
                csvDelimiter: input.limits.csvDelimiter
            )
            initialState = ViewportSyntaxHighlighter.highlight(
                context,
                as: input.fileType,
                baseByteOffset: Int(clamping: contextStart),
                initialState: .neutral,
                limits: stateOnlyLimits
            ).endState
        }
        guard !cancellation.isCancelled else { return nil }

        let absoluteBase = Int(clamping: input.baseByteOffset)
        var limits = input.limits
        func highlight() -> SyntaxHighlightResult {
            ViewportSyntaxHighlighter.highlight(
                input.data, as: input.fileType, baseByteOffset: absoluteBase,
                initialState: initialState, limits: limits
            )
        }
        var highlighted = highlight()
        guard !cancellation.isCancelled else { return nil }

        // Keep full-window coloring for sparse inputs. A dense prefix may use
        // up every span before the first visible row. In that case, ignore
        // offscreen tokens while retaining lexical state and a scroll margin.
        if highlighted.wasTruncated,
           input.visibleRange.upperBound > Int64(highlighted.spans.last?.range.end ?? absoluteBase) {
            let margin = limits.maximumSpans / 4
            limits.firstHighlightedByte = max(0, Int(input.visibleRange.lowerBound - input.baseByteOffset) - margin)
            if limits.firstHighlightedByte > 0 {
                highlighted = highlight()
                guard !cancellation.isCancelled else { return nil }
            }
        }
        let coveredStart = input.baseByteOffset + Int64(limits.firstHighlightedByte)
        let coveredEnd = highlighted.wasTruncated
            ? max(input.visibleRange.upperBound, Int64(highlighted.spans.last?.range.end ?? absoluteBase))
            : input.baseByteOffset + Int64(input.data.count)
        var decorations: [ViewportDecoration] = []
        decorations.reserveCapacity(highlighted.spans.count + input.limits.maximumDiagnostics)
        for (index, span) in highlighted.spans.enumerated() {
            if index.isMultiple(of: 1_024), cancellation.isCancelled { return nil }
            let localStart = span.range.start - absoluteBase
            let localEnd = localStart + span.range.length
            guard localEnd > 0, localStart < input.data.count else { continue }
            let lower = input.decoder.utf16Offset(
                forByteOffset: max(0, localStart),
                bias: .leading
            )
            let upper = input.decoder.utf16Offset(
                forByteOffset: min(input.data.count, localEnd),
                bias: .trailing
            )
            guard upper > lower, upper <= input.decoder.utf16Count else { continue }
            decorations.append(ViewportDecoration(
                utf16Location: lower,
                utf16Length: upper - lower,
                kind: .semantic(span.kind)
            ))
        }

        if input.baseByteOffset == 0,
           Int64(input.data.count) == input.documentByteCount {
            let diagnostics = SyntaxDiagnostics.inspect(
                input.data,
                as: input.fileType,
                baseByteOffset: 0,
                limits: input.limits
            )
            guard !cancellation.isCancelled else { return nil }
            for diagnostic in diagnostics {
                let lower = input.decoder.utf16Offset(
                    forByteOffset: diagnostic.range.start,
                    bias: .leading
                )
                let upper = input.decoder.utf16Offset(
                    forByteOffset: diagnostic.range.end,
                    bias: .trailing
                )
                guard lower < input.decoder.utf16Count else { continue }
                decorations.append(ViewportDecoration(
                    utf16Location: lower,
                    utf16Length: max(1, upper - lower),
                    kind: .diagnostic(message: diagnostic.message)
                ))
            }
        }

        guard !cancellation.isCancelled else { return nil }
        let folds = SyntaxFoldDiscovery.discover(
            input.data,
            as: input.fileType,
            baseByteOffset: absoluteBase,
            limits: input.limits
        )
        let bracketPairs = input.highlightMatchingBrackets
            ? matchingBrackets(in: input.data, syntax: highlighted, base: absoluteBase,
                               firstByte: limits.firstHighlightedByte)
            : []
        guard !cancellation.isCancelled else { return nil }

        return ViewportSyntaxOutput(
            generation: input.generation,
            viewportData: input.data,
            baseByteOffset: input.baseByteOffset,
            highlightedRange: coveredStart..<coveredEnd,
            decorations: decorations,
            folds: folds.ranges,
            bracketPairs: bracketPairs
        )
    }

    /// Pair only bytes for which we have lexical context. A literal brace in
    /// a JSON string or a SQL comment must never match a structural brace.
    /// This runs off the main thread once per syntax pass, never per keystroke
    /// or caret movement. Neither the stack nor the pairs outlive a viewport.
    private static func matchingBrackets(
        in data: Data, syntax: SyntaxHighlightResult, base: Int, firstByte: Int
    ) -> [Range<Int>] {
        data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            let end = syntax.wasTruncated ? min(bytes.count, (syntax.spans.last?.range.end ?? base) - base) : bytes.count
            var stack = [Int]()
            var pairs = [Range<Int>]()
            var index = firstByte
            var spanIndex = 0
            while index < end {
                while spanIndex < syntax.spans.count, syntax.spans[spanIndex].range.end <= base + index {
                    spanIndex += 1
                }
                if spanIndex < syntax.spans.count {
                    let span = syntax.spans[spanIndex]
                    if span.range.start <= base + index {
                        switch span.kind {
                        case .comment, .string, .key, .attributeValue:
                            index = span.range.end - base
                            continue
                        default: break
                        }
                    }
                }
                switch bytes[index] {
                case 0x28, 0x5B, 0x7B: stack.append(index)
                case 0x29, 0x5D, 0x7D:
                    if let open = stack.popLast() {
                        let expected: UInt8 = bytes[index] == 0x29 ? 0x28 : bytes[index] - 2
                        if bytes[open] == expected { pairs.append(open..<(index + 1)) }
                        else { stack.removeAll(keepingCapacity: true) }
                    }
                default: break
                }
                index += 1
            }
            return pairs
        }
    }
}

/// A TextKit editing surface whose storage is always a bounded byte window.
/// The full document remains in the file-backed piece table owned by the
/// delegate. This prevents UTF-16, glyph, and attribute memory from scaling
/// with file size.
struct VirtualTextEditorPresentationState: Equatable {
    let selection: Range<Int64>
    let anchorByteOffset: Int64
    let horizontalOffset: CGFloat
}

@MainActor
final class VirtualTextEditorView: NSView, NSTextViewDelegate {
    static let maximumViewportBytes = 512 * 1_024
    private static let maximumUnbrokenLineViewportBytes = 8 * 1_024
    private static let maximumViewportLineBreaks = 32 * 1_024
    private static let recenterThreshold = 0.13
    private static let decorationBatchSize = 1_024

    /// Set before installing the delegate to avoid decoding the start of a
    /// large document just to immediately replace it with a distant viewport.
    var initialSourcePosition: (byteOffset: Int64, horizontalOffset: CGFloat?)?

    weak var editorDelegate: VirtualTextEditorDelegate? {
        didSet {
            if oldValue !== editorDelegate {
                residentPurgeState = nil
                selectionOutsideViewport = nil
                selectionAnchor = nil
                rememberedHorizontalOffset = leadingHorizontalOrigin
                    ?? scrollView.contentView.bounds.minX
                if let position = initialSourcePosition, let editorDelegate {
                    initialSourcePosition = nil
                    let offset = min(max(0, position.byteOffset), editorDelegate.editorDocumentByteCount)
                    restorePresentationState(VirtualTextEditorPresentationState(
                        selection: offset..<offset,
                        anchorByteOffset: offset,
                        horizontalOffset: position.horizontalOffset ?? rememberedHorizontalOffset
                    ))
                } else {
                    loadViewport(centeredAt: 0, preferredSelection: nil)
                }
            }
        }
    }

    private let scrollView = NSScrollView()
    private let textView = DocumentSelectionTextView(frame: .zero)
    private let virtualScroller = LighTxtComfortScroller()
    private lazy var rulerView = ViewportLineNumberRuler(scrollView: scrollView, orientation: .verticalRuler)

    private var sourceBytes = Data()
    fileprivate private(set) var decoder = ViewportUTF8Map(data: Data())
    private(set) var viewportRange: Range<Int64> = 0..<0
    private var viewportFirstLine: Int64 = 1
    private var viewportFirstLineStart: Int64 = 0
    private var isApplyingSnapshot = false
    private var isCommittingEdit = false
    private var pendingReplacement: PendingReplacement?
    private var reloadWork: DispatchWorkItem?
    private var syntaxDebounceWork: DispatchWorkItem?
    private var syntaxCancellation: ViewportSyntaxCancellation?
    private var highlightedRange: Range<Int64>?
    private var hasSyntaxDecorations = false
    private var syntaxGeneration: UInt64 = 0
    fileprivate private(set) var preferences = LighTxtSettings.shared.editor
    private var fontSize = LighTxtSettings.shared.editor.pointSize
    private var fontChoice = LighTxtEditorFontChoice.persisted()
    fileprivate var selectionOutsideViewport: Range<Int64>?
    private var selectionAnchor: Int64?
    private var requestedSelectionAfterLoad: Range<Int64>?
    private var usesWrappedLongLineViewport = false
    private var wrapsText: Bool { usesWrappedLongLineViewport || preferences.wordWrap }
    private var bracketPairs: [Range<Int>] = []
    private var markedBrackets: [NSRange] = []
    private var searchHighlights: [NSRange] = []
    private var appearanceTargetsConfigured = false
    private var isSynchronizingTextGeometry = false
    private var lastGeometryContentWidth: CGFloat = 0
    private var rememberedHorizontalOffset: CGFloat = 0
    private var leadingHorizontalOrigin: CGFloat?
    private var presentationRestoreGeneration: UInt64 = 0

    private var residentPurgeState: VirtualTextEditorPresentationState?

    private struct PendingReplacement {
        let localByteRange: Range<Int>
        let globalByteRange: Range<Int64>
        let bytes: Data
    }

    private struct ViewportScrollAnchor {
        let byteOffset: Int64
        let screenOffset: CGFloat
        let horizontalOffset: CGFloat
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configureTextSystem()
        configureLayout()
        appearanceTargetsConfigured = true
        applyResolvedAppearance(refreshSyntax: false)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(clipBoundsChanged(_:)),
            name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(selectionChanged(_:)),
            name: NSTextView.didChangeSelectionNotification,
            object: textView
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(editorFontDidChange(_:)),
            name: .lighTxtEditorFontDidChange,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(editorPreferencesDidChange),
            name: .lighTxtEditorDidChange, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(themeDidChange),
            name: .lighTxtThemeDidChange, object: nil
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        reloadWork?.cancel()
        syntaxDebounceWork?.cancel()
        syntaxCancellation?.cancel()
    }

    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        applyResolvedAppearance()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyResolvedAppearance()
    }

    override func becomeFirstResponder() -> Bool {
        reactivateAfterResidentPurge()
        window?.makeFirstResponder(textView)
        return true
    }

    override func layout() {
        super.layout()
        if leadingHorizontalOrigin == nil, scrollView.contentSize.width > 0 {
            leadingHorizontalOrigin = scrollView.contentView.bounds.minX
            rememberedHorizontalOffset = scrollView.contentView.bounds.minX
        }
        guard abs(textViewportSize.width - lastGeometryContentWidth) > 0.5 else { return }
        synchronizeTextViewGeometry()
    }

    var selectedGlobalByteRange: Range<Int64> {
        if let residentPurgeState { return residentPurgeState.selection }
        if let selectionOutsideViewport { return selectionOutsideViewport }
        return localUTF16RangeToGlobalBytes(textView.selectedRange())
            ?? viewportRange.lowerBound..<viewportRange.lowerBound
    }

    var visibleGlobalByteRange: Range<Int64> {
        if let residentPurgeState {
            return residentPurgeState.anchorByteOffset..<residentPurgeState.anchorByteOffset
        }
        guard !sourceBytes.isEmpty,
              let layoutManager = textView.layoutManager,
              let textContainer = textView.textContainer else { return viewportRange }
        let visibleRect = scrollView.contentView.bounds.offsetBy(
            dx: -textView.textContainerOrigin.x,
            dy: -textView.textContainerOrigin.y
        )
        let glyphRange = layoutManager.glyphRange(forBoundingRect: visibleRect, in: textContainer)
        let characterRange = layoutManager.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
        let lower = decoder.byteOffset(forUTF16Offset: characterRange.location, bias: .leading)
        let upper = decoder.byteOffset(forUTF16Offset: NSMaxRange(characterRange), bias: .trailing)
        return (viewportRange.lowerBound + Int64(lower))..<(viewportRange.lowerBound + Int64(upper))
    }

    func presentationSnapshot() throws -> EditorViewportPresentationSnapshot {
        reactivateAfterResidentPurge()
        let contextStart = max(
            0,
            viewportRange.lowerBound - Int64(Self.maximumViewportBytes)
        )
        let leadingContext: Data
        if contextStart < viewportRange.lowerBound, let editorDelegate {
            leadingContext = try editorDelegate.editorReadBytes(
                in: contextStart..<viewportRange.lowerBound
            )
        } else {
            leadingContext = Data()
        }
        return EditorViewportPresentationSnapshot(
            data: sourceBytes,
            byteRange: viewportRange,
            documentByteCount: editorDelegate?.editorDocumentByteCount ?? Int64(sourceBytes.count),
            leadingContext: leadingContext,
            leadingContextStartByteOffset: contextStart
        )
    }

    func reloadPreservingSelection() {
        if residentPurgeState != nil {
            reactivateAfterResidentPurge()
            return
        }
        let selection = selectedGlobalByteRange
        let visible = visibleGlobalByteRange
        let anchor = visible.lowerBound
        loadViewport(
            centeredAt: anchor,
            preferredSelection: selection,
            preserving: ViewportScrollAnchor(
                byteOffset: anchor,
                screenOffset: 0,
                horizontalOffset: rememberedHorizontalOffset
            )
        )
    }

    /// Captures the logical editor location before the view is temporarily
    /// detached for View mode or a Prettify preview. NSScrollView does not
    /// guarantee that its clip origin survives removal from a hierarchy.
    func capturePresentationState() -> VirtualTextEditorPresentationState {
        if let residentPurgeState { return residentPurgeState }
        return VirtualTextEditorPresentationState(
            selection: selectedGlobalByteRange,
            anchorByteOffset: visibleGlobalByteRange.lowerBound,
            horizontalOffset: rememberedHorizontalOffset
        )
    }

    /// Rebuilds the same bounded viewport and restores its selection/anchor.
    /// This also keeps the caret visible when AppKit reset a detached clip view
    /// to the top-left while another presentation occupied the split pane.
    func restorePresentationState(_ state: VirtualTextEditorPresentationState) {
        if residentPurgeState != nil {
            residentPurgeState = state
            return
        }
        let anchor = ViewportScrollAnchor(
            byteOffset: state.anchorByteOffset,
            screenOffset: 0,
            horizontalOffset: state.horizontalOffset
        )
        loadViewport(
            centeredAt: state.anchorByteOffset,
            preferredSelection: state.selection,
            preserving: anchor
        )

        // NSScrollView performs another document-view tiling pass after a
        // detached editor is reattached. NSTextView can be temporarily shrunk
        // to the clip width during that pass even though its no-wrap content
        // extent was measured synchronously above. Re-measure after forcing
        // the pending tile, then restore the anchor once more. The generation
        // prevents a later viewport load from being overwritten by this work.
        let restoreGeneration = presentationRestoreGeneration
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  self.presentationRestoreGeneration == restoreGeneration,
                  self.residentPurgeState == nil else { return }
            self.layoutSubtreeIfNeeded()
            self.scrollView.tile()
            self.synchronizeTextViewGeometry()
            self.restore(anchor)
        }
    }

    func scrollTo(byteRange: Range<Int64>, select: Bool = true) {
        reactivateAfterResidentPurge()
        guard let delegate = editorDelegate else { return }
        reloadWork?.cancel()
        if select { selectionAnchor = nil }
        let total = delegate.editorDocumentByteCount
        let clampedLower = max(0, min(byteRange.lowerBound, total))
        let clampedUpper = max(clampedLower, min(byteRange.upperBound, total))
        let clamped = clampedLower..<clampedUpper

        if viewportRange.lowerBound <= clampedLower, clampedUpper <= viewportRange.upperBound {
            if select {
                selectGlobalByteRange(clamped, scroll: true)
            } else {
                scrollGlobalByteOffset(clampedLower, verticalFraction: 0.5)
            }
        } else {
            loadViewport(centeredAt: clampedLower, preferredSelection: select ? clamped : nil)
        }
    }

    func restoreRecoverySelection(_ selection: Range<Int64>, viewportByteOffset: Int64) {
        scrollTo(byteRange: selection)
        // Keep the insertion point when a distant saved viewport cannot fit
        // in the same bounded TextKit window.
        if viewportRange.lowerBound <= viewportByteOffset, viewportByteOffset <= viewportRange.upperBound {
            scrollGlobalByteOffset(viewportByteOffset, screenOffset: 0, horizontalOffset: rememberedHorizontalOffset)
        }
        // A programmatic scroll near a window edge can queue a second load
        // centered on that edge, which would displace the restored caret.
        reloadWork?.cancel()
    }

    func useSelectionForFind() -> String? {
        reactivateAfterResidentPurge()
        guard selectionOutsideViewport == nil else { return nil }
        let range = textView.selectedRange()
        guard range.length > 0, range.length <= 16_384 else { return nil }
        return (textView.string as NSString).substring(with: range)
    }

    func setTextEditable(_ editable: Bool) {
        textView.isEditable = editable
        textView.isSelectable = true
    }

    /// Search owns the result set. Retain only the intersection with the
    /// bounded TextKit storage and keep it separate from syntax attributes.
    func setSearchHighlights(_ ranges: [Range<Int64>]) {
        let local = ranges.compactMap { range -> NSRange? in
            let intersection = range.clamped(to: viewportRange)
            guard !intersection.isEmpty else { return nil }
            let lower = decoder.utf16Offset(forByteOffset: Int(intersection.lowerBound - viewportRange.lowerBound), bias: .leading)
            let upper = decoder.utf16Offset(forByteOffset: Int(intersection.upperBound - viewportRange.lowerBound), bias: .trailing)
            return NSRange(location: lower, length: upper - lower)
        }
        guard local != searchHighlights else { return }
        searchHighlights = local
        paintSearchHighlights()
    }

    private func paintSearchHighlights() {
        guard let layout = textView.layoutManager, let length = textView.textStorage?.length,
              length > 0, length == decoder.utf16Count else { return }
        layout.removeTemporaryAttribute(.backgroundColor, forCharacterRange: NSRange(location: 0, length: length))
        let color = LighTxtTheme.resolved(LighTxtTheme.match, for: effectiveAppearance)
        for range in searchHighlights {
            layout.addTemporaryAttribute(.backgroundColor, value: color, forCharacterRange: range)
        }
    }

    func setFontSize(_ size: CGFloat) {
        fontSize = min(30, max(9, size))
        applySelectedFont(refreshSyntax: true)
    }

    func changeFontSize(by delta: CGFloat) { setFontSize(fontSize + delta) }
    func resetFontSize() { setFontSize(preferences.pointSize) }

    /// Releases only the bounded viewport's copied UTF-8/UTF-16 text, syntax
    /// decorations, and TextKit glyph/layout storage. Every accepted edit has
    /// already been committed synchronously to the file-backed piece table, so
    /// this remains safe while the document is dirty. A replacement currently
    /// crossing the AppKit delegate boundary is left resident.
    var hasPurgedRebuildableResidentMemory: Bool { residentPurgeState != nil }

    @discardableResult
    func purgeRebuildableResidentMemory() -> Bool {
        guard residentPurgeState == nil else { return false }
        guard !isCommittingEdit, pendingReplacement == nil else { return false }

        let state = capturePresentationState()
        residentPurgeState = state
        reloadWork?.cancel()
        reloadWork = nil
        _ = invalidateSyntaxAnalysis()
        searchHighlights.removeAll()
        requestedSelectionAfterLoad = nil

        isApplyingSnapshot = true
        sourceBytes = Data()
        decoder = ViewportUTF8Map(data: Data())
        viewportRange = state.anchorByteOffset..<state.anchorByteOffset
        configureTextLayoutForViewport(wrappingLongLines: false)
        resetTextViewGeometryForSnapshot()
        if let layoutManager = textView.layoutManager {
            layoutManager.replaceTextStorage(NSTextStorage())
        } else {
            textView.string = ""
        }
        applyPlainTextAppearance()
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        rulerView.needsDisplay = true
        isApplyingSnapshot = false
        updateVirtualScroller(visibleOffset: state.anchorByteOffset)
        return true
    }

    /// Re-materializes the prior viewport and selection on demand. Repeated
    /// calls are no-ops, and a failed read keeps the saved state for retry.
    func reactivateAfterResidentPurge() {
        guard let state = residentPurgeState else { return }
        residentPurgeState = nil
        loadViewport(
            centeredAt: state.anchorByteOffset,
            preferredSelection: state.selection,
            preserving: ViewportScrollAnchor(
                byteOffset: state.anchorByteOffset,
                screenOffset: 0,
                horizontalOffset: state.horizontalOffset
            )
        )
        if sourceBytes.isEmpty, (editorDelegate?.editorDocumentByteCount ?? 0) > 0 {
            residentPurgeState = state
        }
    }

    private func configureTextSystem() {
        let appearance = effectiveAppearance
        textView.virtualEditor = self
        textView.delegate = self
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isIncrementalSearchingEnabled = false
        textView.usesFindBar = false
        textView.usesFindPanel = false
        textView.drawsBackground = true
        textView.backgroundColor = LighTxtTheme.resolved(LighTxtTheme.editorBackground, for: appearance)
        textView.textColor = LighTxtTheme.resolved(LighTxtTheme.primaryText, for: appearance)
        textView.insertionPointColor = LighTxtTheme.resolved(LighTxtTheme.accent, for: appearance)
        textView.selectedTextAttributes = [
            .backgroundColor: LighTxtTheme.resolved(LighTxtTheme.selection, for: appearance)
        ]
        textView.font = fontChoice.font(ofSize: fontSize)
        textView.textContainerInset = NSSize(width: 12, height: 10)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = true
        textView.autoresizingMask = [.width]
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.containerSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        textView.textContainer?.widthTracksTextView = false
        textView.layoutManager?.allowsNonContiguousLayout = true
        textView.setAccessibilityLabel("Document text")
    }

    private func configureLayout() {
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = textView
        // A single whole-document scroller sits above this clip view. Keeping
        // AppKit's viewport-only vertical scroller visible created a second,
        // contradictory thumb. Trackpad/wheel events still scroll the clip.
        scrollView.hasVerticalScroller = false
        scrollView.hasHorizontalScroller = true
        LighTxtComfortScroller.install(
            in: scrollView,
            vertical: false,
            horizontal: true
        )
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = true
        scrollView.backgroundColor = LighTxtTheme.resolved(
            LighTxtTheme.editorBackground,
            for: effectiveAppearance
        )
        scrollView.contentView.postsBoundsChangedNotifications = true
        scrollView.hasVerticalRuler = true
        scrollView.rulersVisible = preferences.showLineNumbers
        rulerView.font = fontChoice.font(ofSize: max(9, fontSize - 2))
        scrollView.verticalRulerView = rulerView
        // The clip view's true visual leading edge is one ruler width before
        // document x=0. Derive it from the ruler instead of sampling bounds
        // during layout: a newly attached, constraint-sized editor can report
        // x=0 for one pass and would then permanently clip the first 56 points.
        leadingHorizontalOrigin = preferences.showLineNumbers ? -rulerView.ruleThickness : 0
        rememberedHorizontalOffset = leadingHorizontalOrigin ?? 0
        addSubview(scrollView)

        virtualScroller.translatesAutoresizingMaskIntoConstraints = false
        virtualScroller.scrollerStyle = .overlay
        virtualScroller.controlSize = .small
        virtualScroller.target = self
        virtualScroller.action = #selector(virtualScroll(_:))
        virtualScroller.setAccessibilityLabel("Document position")
        addSubview(virtualScroller)

        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
            virtualScroller.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            virtualScroller.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            virtualScroller.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
            virtualScroller.widthAnchor.constraint(equalToConstant:
                LighTxtComfortScroller.scrollerWidth(
                    for: .small,
                    scrollerStyle: .overlay
                )
            )
        ])
    }

    @objc private func themeDidChange() {
        applyResolvedAppearance()
    }

    private func applyResolvedAppearance(refreshSyntax: Bool = true) {
        guard appearanceTargetsConfigured else { return }
        let appearance = effectiveAppearance
        let background = LighTxtTheme.resolved(LighTxtTheme.editorBackground, for: appearance)
        let primary = LighTxtTheme.resolved(LighTxtTheme.primaryText, for: appearance)
        textView.backgroundColor = background
        textView.textColor = primary
        textView.insertionPointColor = LighTxtTheme.resolved(LighTxtTheme.accent, for: appearance)
        textView.selectedTextAttributes = [
            .backgroundColor: LighTxtTheme.resolved(LighTxtTheme.selection, for: appearance)
        ]
        scrollView.backgroundColor = background
        applyPlainTextAppearance(appearance: appearance)
        if !searchHighlights.isEmpty { paintSearchHighlights() }
        rulerView.applyResolvedAppearance(appearance)
        textView.needsDisplay = true
        needsDisplay = true

        if refreshSyntax, !sourceBytes.isEmpty, editorDelegate != nil {
            requestSyntaxAnalysis(debounced: false)
        }
    }

    /// NSScrollView can include the ruler in contentSize, publishing its
    /// actual occupancy as a clip inset. Wrapped text must end before it.
    private var textViewportSize: NSSize {
        var size = scrollView.contentSize
        if wrapsText {
            let insets = scrollView.contentView.contentInsets
            size.width = max(1, size.width - insets.left - insets.right)
        }
        return size
    }

    private func synchronizeTextViewGeometry() {
        guard !isSynchronizingTextGeometry else { return }
        isSynchronizingTextGeometry = true
        defer { isSynchronizingTextGeometry = false }
        let contentSize = textViewportSize
        guard contentSize.width > 0, contentSize.height > 0 else { return }
        lastGeometryContentWidth = contentSize.width
        textView.minSize = contentSize
        if wrapsText {
            textView.maxSize = NSSize(
                width: contentSize.width,
                height: CGFloat.greatestFiniteMagnitude
            )
            textView.textContainer?.containerSize = NSSize(
                width: max(1, contentSize.width - 2 * textView.textContainerInset.width),
                height: CGFloat.greatestFiniteMagnitude
            )
        } else {
            textView.maxSize = NSSize(
                width: CGFloat.greatestFiniteMagnitude,
                height: CGFloat.greatestFiniteMagnitude
            )
        }
        var provisional = textView.frame.size
        provisional.width = wrapsText
            ? contentSize.width
            : max(contentSize.width, provisional.width)
        provisional.height = max(contentSize.height, provisional.height)
        if provisional != textView.frame.size { textView.setFrameSize(provisional) }

        guard let layoutManager = textView.layoutManager,
              let textContainer = textView.textContainer else { return }
        layoutManager.ensureLayout(for: textContainer)
        let used = layoutManager.usedRect(for: textContainer)
        let insets = textView.textContainerInset
        let width = wrapsText
            ? contentSize.width
            : max(contentSize.width, ceil(used.maxX + insets.width * 2))
        let height = max(contentSize.height, ceil(used.maxY + insets.height * 2))
        let target = NSSize(width: width, height: height)
        // NSTextView's default minimum remains the clip width even after its
        // frame has been expanded to fit a no-wrap line. NSScrollView may use
        // that stale minimum on a later tiling pass and collapse the document
        // view, losing horizontal position. Publish the measured extent as the
        // minimum until the next snapshot/geometry measurement resets it.
        textView.minSize = NSSize(
            width: wrapsText ? contentSize.width : width,
            height: contentSize.height
        )
        if target != textView.frame.size {
            textView.setFrameSize(target)
        }
    }

    private func resetTextViewGeometryForSnapshot() {
        let contentSize = textViewportSize
        let width = max(1, contentSize.width)
        let height = max(1, contentSize.height)
        textView.minSize = NSSize(width: width, height: height)
        textView.setFrameSize(NSSize(width: width, height: height))
    }

    private func configureTextLayoutForViewport(wrappingLongLines: Bool) {
        usesWrappedLongLineViewport = wrappingLongLines
        scrollView.hasHorizontalScroller = !wrapsText
        if !wrapsText {
            LighTxtComfortScroller.install(
                in: scrollView,
                vertical: false,
                horizontal: true
            )
        }
        textView.isHorizontallyResizable = !wrapsText
        // A no-wrap document view owns its measured content width. Leaving
        // `.width` set lets NSScrollView's next tiling pass collapse a wide
        // detached/re-attached editor back to the clip width, destroying the
        // horizontal position we just restored. Wrapped viewports do track
        // the clip width and therefore retain the normal autoresizing mask.
        textView.autoresizingMask = wrapsText ? [.width] : []
        textView.textContainer?.widthTracksTextView = wrapsText
        textView.textContainer?.lineBreakMode = wrappingLongLines ? .byCharWrapping : .byWordWrapping

        if wrapsText {
            rememberedHorizontalOffset = leadingHorizontalOrigin
                ?? scrollView.contentView.bounds.minX
            let width = max(1, textViewportSize.width)
            textView.maxSize = NSSize(
                width: width,
                height: CGFloat.greatestFiniteMagnitude
            )
            textView.textContainer?.containerSize = NSSize(
                width: max(1, width - 2 * textView.textContainerInset.width),
                height: CGFloat.greatestFiniteMagnitude
            )
        } else {
            textView.maxSize = NSSize(
                width: CGFloat.greatestFiniteMagnitude,
                height: CGFloat.greatestFiniteMagnitude
            )
            textView.textContainer?.containerSize = NSSize(
                width: CGFloat.greatestFiniteMagnitude,
                height: CGFloat.greatestFiniteMagnitude
            )
        }
    }

    private func loadViewport(
        centeredAt requestedOffset: Int64,
        preferredSelection: Range<Int64>?,
        preserving anchor: ViewportScrollAnchor? = nil
    ) {
        presentationRestoreGeneration &+= 1
        reloadWork?.cancel()
        let generation = invalidateSyntaxAnalysis()
        guard let delegate = editorDelegate else { return }

        let total = max(0, delegate.editorDocumentByteCount)
        let center = min(max(0, requestedOffset), total)
        // Keep typing headroom even when the original file fills the window.
        // Wrapping increases the number of line fragments TextKit lays out
        // per source byte. Keep less offscreen text in that mode.
        let budget = preferences.wordWrap ? Self.maximumViewportBytes / 2 : Self.maximumViewportBytes
        let capacity = Int64(total > budget ? budget - 16 * 1_024 : budget)
        var lower = max(0, center - capacity / 2)
        var upper = min(total, lower + capacity)
        lower = max(0, upper - capacity)

        do {
            LighTxtSignpost.begin("ViewportRead", bytes: min(capacity, total))
            let aligned = try utf8AlignedViewportRange(
                lower..<upper,
                totalByteCount: total,
                maximumByteCount: capacity,
                delegate: delegate
            )
            lower = aligned.lowerBound
            upper = aligned.upperBound
            var bytes = try delegate.editorReadBytes(in: lower..<upper)

            // TextKit's no-wrap horizontal extent becomes a compositor surface.
            // A 512 KiB minified line is millions of pixels wide, and macOS can
            // retain one such graphics allocation after every virtual jump. Keep
            // the large viewport for normal line-oriented files, but page through
            // unusually long lines with a much smaller, still-editable window.
            let longLineCapacity = Int64(Self.maximumUnbrokenLineViewportBytes - 256)
            var usesLongLineViewport = false
            var lineBreaks = 0
            if bytes.count > Self.maximumUnbrokenLineViewportBytes,
               Self.containsUnbrokenLineLonger(
                   than: Self.maximumUnbrokenLineViewportBytes,
                   in: bytes, lineBreaks: &lineBreaks
               ) {
                var narrowLower = max(0, center - longLineCapacity / 2)
                let narrowUpper = min(total, narrowLower + longLineCapacity)
                narrowLower = max(0, narrowUpper - longLineCapacity)
                let narrow = try utf8AlignedViewportRange(
                    narrowLower..<narrowUpper,
                    totalByteCount: total,
                    maximumByteCount: longLineCapacity,
                    delegate: delegate
                )
                lower = narrow.lowerBound
                upper = narrow.upperBound
                bytes = try delegate.editorReadBytes(in: lower..<upper)
                usesLongLineViewport = true
            } else if lineBreaks > Self.maximumViewportLineBreaks {
                // Dense data (e.g. one ID per line) can otherwise trigger
                // hundreds of thousands of paragraph layouts in one jump.
                let range = Self.denseLineWindow(in: bytes, around: Int(center - lower))
                lower += Int64(range.lowerBound)
                bytes = bytes.subdata(in: range)
            }
            LighTxtSignpost.end("ViewportRead", bytes: Int64(bytes.count))

            if !searchHighlights.isEmpty { setSearchHighlights([]) }
            sourceBytes = bytes
            decoder = ViewportUTF8Map(data: bytes)
            viewportRange = lower..<(lower + Int64(bytes.count))
            let location = delegate.editorLineLocation(at: lower)
            viewportFirstLine = location.lineNumber
            viewportFirstLineStart = location.lineStartByteOffset
            selectionOutsideViewport = nil
            requestedSelectionAfterLoad = preferredSelection

            isApplyingSnapshot = true
            configureTextLayoutForViewport(wrappingLongLines: usesLongLineViewport)
            resetTextViewGeometryForSnapshot()
            applyPlainTextAppearance(installingSnapshot: true)
            textView.setSelectedRange(NSRange(location: 0, length: 0))
            synchronizeTextViewGeometry()

            rulerView.viewportStartLine = viewportFirstLine
            rulerView.viewportStartsAtLineBoundary = viewportFirstLineStart == lower
            rulerView.needsDisplay = true
            restoreRequestedSelectionOrCenter(center, preserving: anchor)
            isApplyingSnapshot = false
            if preferredSelection != nil { updateSelectionStatus() }
            updateVirtualScroller(visibleOffset: center)
            delegate.editorDidLoadViewport(byteRange: viewportRange)
            delegate.editorDidExpose(byteRange: visibleGlobalByteRange)
            startSyntaxAnalysis(generation: generation)
        } catch {
            LighTxtSignpost.end("ViewportRead", bytes: 0)
            editorDelegate?.editorDidFail(error)
        }
    }

    /// Moves viewport edges to UTF-8 scalar boundaries using two four-byte
    /// probes. The materialized text window itself never exceeds 512 KiB.
    private func utf8AlignedViewportRange(
        _ desired: Range<Int64>,
        totalByteCount: Int64,
        maximumByteCount: Int64,
        delegate: VirtualTextEditorDelegate
    ) throws -> Range<Int64> {
        guard !desired.isEmpty else { return desired }
        var lower = desired.lowerBound

        // The last window has no space to grow at the right. Trim its
        // leading partial scalar instead of pushing the true EOF out of view.
        if desired.upperBound == totalByteCount, lower > 0 {
            let probe = try delegate.editorReadBytes(in: lower..<(lower + min(3, totalByteCount - lower)))
            lower += Int64(probe.prefix(while: Self.isUTF8Continuation).count)
            return lower..<totalByteCount
        }

        if lower > 0, lower < totalByteCount {
            let probeStart = max(0, lower - 3)
            let probe = try delegate.editorReadBytes(in: probeStart..<min(totalByteCount, lower + 1))
            var index = Int(lower - probeStart)
            while lower > probeStart,
                  index < probe.count,
                  Self.isUTF8Continuation(probe[index]) {
                lower -= 1
                index -= 1
            }
        }

        let capacity = max(0, maximumByteCount)
        var upper = min(totalByteCount, lower + capacity)
        if upper < totalByteCount {
            let probeStart = max(lower, upper - 3)
            let probe = try delegate.editorReadBytes(in: probeStart..<min(totalByteCount, upper + 1))
            var index = Int(upper - probeStart)
            while upper > probeStart,
                  index < probe.count,
                  Self.isUTF8Continuation(probe[index]) {
                upper -= 1
                index -= 1
            }
        }
        return lower..<max(lower, upper)
    }

    private static func containsUnbrokenLineLonger(
        than maximumByteCount: Int,
        in data: Data, lineBreaks: inout Int
    ) -> Bool {
        data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            var start = 0
            for i in bytes.indices where bytes[i] == 0x0A || bytes[i] == 0x0D {
                if i - start > maximumByteCount { return true }
                if bytes[i] != 0x0A || i == 0 || bytes[i - 1] != 0x0D { lineBreaks += 1 }
                start = i + 1
            }
            return bytes.count - start > maximumByteCount
        }
    }

    /// Trim on complete line endings so neither UTF-8 scalars nor CRLF
    /// pairs are split. The center stays resident even at BOF and EOF.
    private static func denseLineWindow(in data: Data, around center: Int) -> Range<Int> {
        data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            func isBreak(_ i: Int) -> Bool {
                bytes[i] == 0x0A || (bytes[i] == 0x0D && (i + 1 == bytes.count || bytes[i + 1] != 0x0A))
            }
            let half = maximumViewportLineBreaks / 2
            var lower = 0, upper = bytes.count, count = 0
            for i in (0..<center).reversed() where isBreak(i) {
                count += 1
                if count == half { lower = i + 1; break }
            }
            count = 0
            for i in center..<bytes.count where isBreak(i) {
                count += 1
                if count == half { upper = i + 1; break }
            }
            return lower..<upper
        }
    }

    private static func isUTF8Continuation(_ byte: UInt8) -> Bool {
        byte & 0xC0 == 0x80
    }

    private func restoreRequestedSelectionOrCenter(
        _ center: Int64,
        preserving anchor: ViewportScrollAnchor?
    ) {
        if let selection = requestedSelectionAfterLoad {
            requestedSelectionAfterLoad = nil
            let total = editorDelegate?.editorDocumentByteCount ?? 0
            let clamped = selection.clamped(to: 0..<total)
            if !clamped.isEmpty || viewportRange.lowerBound <= clamped.lowerBound
                && clamped.upperBound <= viewportRange.upperBound {
                selectGlobalByteRange(clamped, scroll: anchor == nil)
                if let anchor { restore(anchor) }
                return
            }
        }
        let target = anchor?.byteOffset ?? center
        let local = Int(max(0, min(Int64(sourceBytes.count), target - viewportRange.lowerBound)))
        let utf16 = decoder.utf16Offset(forByteOffset: local, bias: .leading)
        textView.setSelectedRange(NSRange(location: utf16, length: 0))
        if let anchor {
            restore(anchor)
        } else {
            scrollGlobalByteOffset(target, verticalFraction: 0.5)
        }
    }

    private func restore(_ anchor: ViewportScrollAnchor) {
        scrollGlobalByteOffset(
            anchor.byteOffset,
            screenOffset: anchor.screenOffset,
            horizontalOffset: anchor.horizontalOffset
        )
    }

    private func scrollGlobalByteOffset(_ offset: Int64, verticalFraction: CGFloat) {
        let clip = scrollView.contentView
        let position = verticalPosition(forGlobalByteOffset: offset)
        scrollClip(
            toY: position - clip.bounds.height * verticalFraction,
            horizontalOffset: rememberedHorizontalOffset
        )
    }

    private func scrollGlobalByteOffset(
        _ offset: Int64,
        screenOffset: CGFloat,
        horizontalOffset: CGFloat
    ) {
        scrollClip(
            toY: verticalPosition(forGlobalByteOffset: offset) - screenOffset,
            horizontalOffset: horizontalOffset
        )
    }

    private func verticalPosition(forGlobalByteOffset offset: Int64) -> CGFloat {
        guard let layoutManager = textView.layoutManager,
              layoutManager.numberOfGlyphs > 0 else { return 0 }
        let local = Int(max(0, min(Int64(sourceBytes.count), offset - viewportRange.lowerBound)))
        let utf16 = decoder.utf16Offset(forByteOffset: local, bias: .leading)
        let character = min(utf16, max(0, decoder.utf16Count - 1))
        let glyph = min(
            layoutManager.glyphIndexForCharacter(at: character),
            layoutManager.numberOfGlyphs - 1
        )
        let line = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        return line.minY + textView.textContainerOrigin.y
    }

    private func scrollClip(toY requestedY: CGFloat, horizontalOffset: CGFloat) {
        let clip = scrollView.contentView
        let maximumY = max(0, textView.frame.height - clip.bounds.height)
        let leadingX = leadingHorizontalOrigin ?? min(0, clip.bounds.minX)
        let maximumX = leadingX + max(0, textView.frame.width - clip.bounds.width)
        clip.scroll(to: NSPoint(
            x: min(max(leadingX, horizontalOffset), maximumX),
            y: min(max(0, requestedY), maximumY)
        ))
        scrollView.reflectScrolledClipView(clip)
        // Bounds-change notifications are intentionally ignored while a new
        // viewport snapshot is being installed. Programmatic restoration
        // still has to publish the clamped value, otherwise a detach/reattach
        // can visually restore the horizontal position while leaving the
        // remembered position at AppKit's temporary leading-edge value.
        rememberedHorizontalOffset = clip.bounds.minX
    }

    private func selectGlobalByteRange(_ global: Range<Int64>, scroll: Bool) {
        let visible = global.clamped(to: viewportRange)
        selectionOutsideViewport = visible == global ? nil : global
        let lowerByte = Int(visible.lowerBound - viewportRange.lowerBound)
        let upperByte = Int(visible.upperBound - viewportRange.lowerBound)
        let lowerUTF16 = decoder.utf16Offset(forByteOffset: lowerByte, bias: .leading)
        let upperUTF16 = decoder.utf16Offset(forByteOffset: upperByte, bias: .trailing)
        let range = NSRange(location: lowerUTF16, length: max(0, upperUTF16 - lowerUTF16))
        textView.setSelectedRange(range)
        if scroll {
            textView.scrollRangeToVisible(range)
            let clip = scrollView.contentView
            scrollClip(
                toY: clip.bounds.minY,
                horizontalOffset: clip.bounds.minX
            )
            // Loading a new bounded viewport keeps `isApplyingSnapshot` true,
            // so the bounds observer deliberately ignores this programmatic
            // selection scroll. `scrollClip` both normalizes the result to the
            // editor's ruler-aware extent and publishes the physical offset.
        }
    }

    // All unchanged lines in this layout already meet the limit. Only the
    // inserted content and the two touching line fragments can exceed it.
    private func editCreatesLongLine(replacing range: Range<Int>, with bytes: Data) -> Bool {
        let limit = Self.maximumUnbrokenLineViewportBytes
        guard sourceBytes.count - range.count + bytes.count > limit else { return false }
        var lineLength = 0
        var cursor = range.lowerBound
        while cursor > 0, lineLength <= limit {
            cursor -= 1
            let byte = sourceBytes[cursor]
            if byte == 0x0A || byte == 0x0D { break }
            lineLength += 1
        }
        for byte in bytes {
            if byte == 0x0A || byte == 0x0D {
                lineLength = 0
            } else {
                lineLength += 1
                if lineLength > limit { return true }
            }
        }
        cursor = range.upperBound
        while cursor < sourceBytes.count, lineLength <= limit {
            let byte = sourceBytes[cursor]
            if byte == 0x0A || byte == 0x0D { break }
            lineLength += 1
            cursor += 1
        }
        return lineLength > limit
    }

    fileprivate func selectEntireDocument() {
        guard let delegate = editorDelegate else { return }
        selectGlobalByteRange(0..<delegate.editorDocumentByteCount, scroll: false)
        selectionAnchor = nil
        updateSelectionStatus()
    }

    fileprivate func moveToDocumentBoundary(toEnd: Bool, extending: Bool) {
        reactivateAfterResidentPurge()
        guard let delegate = editorDelegate else { return }
        let target = toEnd ? delegate.editorDocumentByteCount : 0
        let selection = selectedGlobalByteRange
        let anchor: Int64
        if !extending {
            anchor = target
        } else if let selectionAnchor,
                  selectionAnchor == selection.lowerBound || selectionAnchor == selection.upperBound {
            anchor = selectionAnchor
        } else {
            anchor = toEnd ? selection.lowerBound : selection.upperBound
        }
        let range = min(anchor, target)..<max(anchor, target)
        if viewportRange.lowerBound <= target, target <= viewportRange.upperBound {
            selectGlobalByteRange(range, scroll: false)
            updateSelectionStatus()
        } else {
            loadViewport(centeredAt: target, preferredSelection: range)
            guard viewportRange.lowerBound <= target, target <= viewportRange.upperBound else { return }
        }
        selectionAnchor = extending ? anchor : nil
        // For a selection wider than the screen, reveal the moving endpoint.
        textView.scrollRangeToVisible(NSRange(location: toEnd ? decoder.utf16Count : 0, length: 0))
        reloadWork?.cancel()
    }

    fileprivate var canChangeSelectedText: Bool {
        textView.isEditable && !isApplyingSnapshot && !isCommittingEdit && editorDelegate?.editorAllowsTextMutation == true
    }

    fileprivate func deleteExtendedSelection() -> Bool {
        guard let range = selectionOutsideViewport, let delegate = editorDelegate else { return false }
        guard canChangeSelectedText else { NSSound.beep(); return true }
        do {
            try delegate.editorReplaceBytes(in: range, with: Data())
            selectionOutsideViewport = nil
            delegate.editorDidCommitEdit(replaced: range, insertedByteCount: 0)
            let caret = range.lowerBound
            loadViewport(centeredAt: caret, preferredSelection: caret..<caret)
        } catch {
            delegate.editorDidFail(error)
        }
        return true
    }

    func transferExtendedSelection(cut: Bool, publish: (NSPasteboardItem) throws -> Void) -> Bool {
        guard let range = selectionOutsideViewport, let delegate = editorDelegate else { return false }
        guard !cut || canChangeSelectedText else { NSSound.beep(); return true }
        do {
            let snapshot = try delegate.editorSnapshot()
            let item = NSPasteboardItem()
            let provider = SelectionPasteboardProvider(snapshot: snapshot, range: range)
            guard item.setDataProvider(provider, forTypes: [.string]) else { throw CocoaError(.fileWriteUnknown) }
            try publish(item)
            if cut, editorDelegate === delegate, selectionOutsideViewport == range,
               try delegate.editorSnapshot().revision == snapshot.revision {
                _ = deleteExtendedSelection()
            }
        } catch {
            delegate.editorDidFail(error)
        }
        return true
    }

    func textView(
        _ textView: NSTextView,
        shouldChangeTextIn affectedCharRange: NSRange,
        replacementString: String?
    ) -> Bool {
        guard !isApplyingSnapshot, !isCommittingEdit,
              textView.isEditable, editorDelegate?.editorAllowsTextMutation == true,
              let localSelection = localUTF16RangeToGlobalBytes(affectedCharRange) else { return isApplyingSnapshot }

        let globalRange = affectedCharRange == textView.selectedRange()
            ? selectionOutsideViewport ?? localSelection : localSelection
        let replacement = replacementString ?? ""
        let replacementBytes = Data(replacement.utf8)
        let localLower = Int(localSelection.lowerBound - viewportRange.lowerBound)
        let localUpper = Int(localSelection.upperBound - viewportRange.lowerBound)
        let pending = PendingReplacement(
            localByteRange: localLower..<localUpper,
            globalByteRange: globalRange,
            bytes: replacementBytes
        )

        do {
            isCommittingEdit = true
            try editorDelegate?.editorReplaceBytes(in: globalRange, with: replacementBytes)
            // Clear temporary attributes before TextKit shifts their indexes.
            if !markedBrackets.isEmpty {
                bracketPairs.removeAll()
                updateMatchingBrackets()
            }

            let projectedViewportByteCount = sourceBytes.count
                - pending.localByteRange.count
                + replacementBytes.count
            let requiresReload = globalRange != localSelection
                || projectedViewportByteCount > Self.maximumViewportBytes
                || (usesWrappedLongLineViewport
                    ? projectedViewportByteCount > Self.maximumUnbrokenLineViewportBytes
                    : editCreatesLongLine(replacing: pending.localByteRange, with: replacementBytes))
            if requiresReload {
                // TextKit cannot represent this edit in its current window.
                // Repaint after the delegate call unwinds.
                selectionOutsideViewport = nil
                let caret = globalRange.lowerBound + Int64(replacementBytes.count)
                let editingDelegate = editorDelegate
                DispatchQueue.main.async { [weak self, weak editingDelegate] in
                    guard let self else { return }
                    self.isCommittingEdit = false
                    guard let editingDelegate, self.editorDelegate === editingDelegate else { return }
                    editingDelegate.editorDidCommitEdit(
                        replaced: globalRange,
                        insertedByteCount: Int64(replacementBytes.count)
                    )
                    self.loadViewport(
                        centeredAt: caret,
                        preferredSelection: caret..<caret
                    )
                }
                return false
            }

            selectionOutsideViewport = nil
            isCommittingEdit = false
            pendingReplacement = pending
            return true
        } catch {
            isCommittingEdit = false
            editorDelegate?.editorDidFail(error)
            NSSound.beep()
            return false
        }
    }

    func textDidChange(_ notification: Notification) {
        guard !isApplyingSnapshot, let replacement = pendingReplacement else { return }
        pendingReplacement = nil

        sourceBytes.replaceSubrange(replacement.localByteRange, with: replacement.bytes)
        viewportRange = viewportRange.lowerBound..<(
            viewportRange.upperBound
                - Int64(replacement.localByteRange.count)
                + Int64(replacement.bytes.count)
        )
        decoder = ViewportUTF8Map(data: sourceBytes)
        if !searchHighlights.isEmpty { setSearchHighlights([]) }
        editorDelegate?.editorDidCommitEdit(
            replaced: replacement.globalByteRange,
            insertedByteCount: Int64(replacement.bytes.count)
        )
        editorDelegate?.editorDidLoadViewport(byteRange: viewportRange)
        rulerView.needsDisplay = true
        synchronizeTextViewGeometry()
        editorDelegate?.editorDidExpose(byteRange: visibleGlobalByteRange)
        requestSyntaxAnalysis(debounced: true)
        scheduleRecenterIfNeeded(forceWhenOversized: sourceBytes.count > Self.maximumViewportBytes)
        updateSelectionStatus()
    }

    @objc private func editorFontDidChange(_ notification: Notification) {
        let rawValue = notification.userInfo?[LighTxtFontController.notificationChoiceKey] as? String
        let updatedChoice = rawValue.flatMap(LighTxtEditorFontChoice.init(rawValue:))
            ?? LighTxtEditorFontChoice.persisted()
        guard updatedChoice != fontChoice else { return }
        fontChoice = updatedChoice
        applySelectedFont(refreshSyntax: true)
    }

    @objc private func editorPreferencesDidChange() {
        let previous = preferences
        preferences = LighTxtSettings.shared.editor
        let resized = previous.pointSize != preferences.pointSize
        let relayout = resized || previous.spacing != preferences.spacing
            || previous.tabColumns != preferences.tabColumns
            || previous.wordWrap != preferences.wordWrap
            || previous.showLineNumbers != preferences.showLineNumbers
        if relayout {
            let byte = visibleGlobalByteRange.lowerBound
            let offset = verticalPosition(forGlobalByteOffset: byte) - scrollView.contentView.bounds.minY
            let horizontal = rememberedHorizontalOffset - (leadingHorizontalOrigin ?? 0)
            isApplyingSnapshot = true
            if resized { fontSize = preferences.pointSize }
            if previous.showLineNumbers != preferences.showLineNumbers {
                scrollView.rulersVisible = preferences.showLineNumbers
                leadingHorizontalOrigin = preferences.showLineNumbers ? -rulerView.ruleThickness : 0
            }
            configureTextLayoutForViewport(wrappingLongLines: usesWrappedLongLineViewport)
            scrollView.tile()
            applySelectedFont(refreshSyntax: resized)
            scrollGlobalByteOffset(byte, screenOffset: offset,
                                   horizontalOffset: (leadingHorizontalOrigin ?? 0) + (wrapsText ? 0 : horizontal))
            isApplyingSnapshot = false
            editorDelegate?.editorDidExpose(byteRange: visibleGlobalByteRange)
        }
        if previous.highlightMatchingBrackets != preferences.highlightMatchingBrackets {
            if preferences.highlightMatchingBrackets {
                if !sourceBytes.isEmpty && !resized { requestSyntaxAnalysis(debounced: false) }
            } else {
                bracketPairs.removeAll()
                updateMatchingBrackets()
            }
        }
        textView.needsDisplay = true
    }

    private func paragraphStyle(for font: NSFont) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.tabStops = []
        style.defaultTabInterval = (" " as NSString).size(withAttributes: [.font: font]).width * CGFloat(preferences.tabColumns)
        style.lineSpacing = preferences.spacing
        style.lineBreakMode = usesWrappedLongLineViewport ? .byCharWrapping : .byWordWrapping
        return style
    }

    private func applySelectedFont(refreshSyntax: Bool) {
        let editorFont = fontChoice.font(ofSize: fontSize)
        let paragraph = paragraphStyle(for: editorFont)
        textView.typingAttributes[.paragraphStyle] = paragraph
        if refreshSyntax {
            textView.font = editorFont
            textView.typingAttributes[.font] = editorFont
        }
        rulerView.font = fontChoice.font(ofSize: max(9, fontSize - 2))

        if let storage = textView.textStorage, storage.length > 0 {
            let fullRange = NSRange(location: 0, length: storage.length)
            storage.addAttribute(.paragraphStyle, value: paragraph, range: fullRange)
            textView.layoutManager?.invalidateLayout(
                forCharacterRange: fullRange,
                actualCharacterRange: nil
            )
            textView.layoutManager?.invalidateDisplay(forCharacterRange: fullRange)
        }
        synchronizeTextViewGeometry()
        textView.needsDisplay = true
        rulerView.needsDisplay = true

        if refreshSyntax, !sourceBytes.isEmpty, editorDelegate != nil {
            requestSyntaxAnalysis(debounced: false)
            if !isApplyingSnapshot { editorDelegate?.editorDidExpose(byteRange: visibleGlobalByteRange) }
        }
    }

    @objc private func selectionChanged(_ notification: Notification) {
        guard !isApplyingSnapshot else { return }
        if let selectionOutsideViewport,
           localUTF16RangeToGlobalBytes(textView.selectedRange()) != selectionOutsideViewport.clamped(to: viewportRange) {
            self.selectionOutsideViewport = nil
        }
        // Native Shift+Arrow may precede a whole-document extension.
        // The shared endpoint of the old and new ranges is the anchor.
        if selectionOutsideViewport == nil {
            let current = selectedGlobalByteRange
            selectionAnchor = nil
            if !current.isEmpty,
               let old = notification.userInfo?["NSOldSelectedCharacterRange"] as? NSValue,
               let prior = localUTF16RangeToGlobalBytes(old.rangeValue) {
                if prior.lowerBound == current.lowerBound { selectionAnchor = current.lowerBound }
                else if prior.upperBound == current.upperBound { selectionAnchor = current.upperBound }
            }
        }
        textView.needsDisplay = true
        updateSelectionStatus()
    }

    private func updateSelectionStatus() {
        if preferences.highlightMatchingBrackets { updateMatchingBrackets() }
        let range = selectedGlobalByteRange
        let caret = range.lowerBound
        let location = editorDelegate?.editorLineLocation(at: caret)
            ?? EditorLineLocation(lineNumber: viewportFirstLine, lineStartByteOffset: viewportFirstLineStart)
        let columnBytes = max(0, caret - location.lineStartByteOffset)
        editorDelegate?.editorSelectionDidChange(
            byteRange: range,
            line: location.lineNumber,
            column: Int(min(Int64(Int.max), columnBytes)) + 1
        )
    }

    private func updateMatchingBrackets() {
        guard let layout = textView.layoutManager, let length = textView.textStorage?.length else { return }
        for range in markedBrackets where NSMaxRange(range) <= length {
            layout.removeTemporaryAttribute(.underlineStyle, forCharacterRange: range)
            layout.removeTemporaryAttribute(.underlineColor, forCharacterRange: range)
        }
        markedBrackets.removeAll(keepingCapacity: true)
        let selection = textView.selectedRange()
        guard preferences.highlightMatchingBrackets, !bracketPairs.isEmpty, selectionOutsideViewport == nil,
              selection.length == 0, selection.location <= length, length == decoder.utf16Count else { return }
        let caret = decoder.byteOffset(forUTF16Offset: selection.location, bias: .leading)
        for index in [caret - 1, caret] where index >= 0 && index < sourceBytes.count {
            switch sourceBytes[index] {
            case 0x28, 0x29, 0x5B, 0x5D, 0x7B, 0x7D: break
            default: continue
            }
            guard let pair = bracketPairs.first(where: { $0.lowerBound == index || $0.upperBound - 1 == index }) else { continue }
            let accent = LighTxtTheme.resolved(LighTxtTheme.accent, for: effectiveAppearance)
            for endpoint in [pair.lowerBound, pair.upperBound - 1] {
                let offset = decoder.utf16Offset(forByteOffset: endpoint, bias: .leading)
                let range = NSRange(location: offset, length: 1)
                layout.addTemporaryAttributes([.underlineStyle: NSUnderlineStyle.thick.rawValue, .underlineColor: accent],
                                              forCharacterRange: range)
                markedBrackets.append(range)
            }
            break
        }
    }

    private func localUTF16RangeToGlobalBytes(_ range: NSRange) -> Range<Int64>? {
        guard range.location != NSNotFound,
              range.location >= 0,
              NSMaxRange(range) <= decoder.utf16Count else { return nil }
        let localLower = decoder.byteOffset(forUTF16Offset: range.location, bias: .leading)
        let localUpper = decoder.byteOffset(forUTF16Offset: NSMaxRange(range), bias: .trailing)
        return (viewportRange.lowerBound + Int64(localLower))..<(viewportRange.lowerBound + Int64(localUpper))
    }

    /// Resolve only on Command-click. Opening a JSON document or typing in it
    /// never scans the viewport for links or adds attributes to editable text.
    func jsonWebLink(at point: NSPoint, modifiers: NSEvent.ModifierFlags) -> URL? {
        guard modifiers.intersection([.command, .shift, .option, .control]) == .command,
              let delegate = editorDelegate, delegate.editorSyntaxFileType.hasJSONTree,
              !isApplyingSnapshot, !isCommittingEdit, !textView.hasMarkedText(),
              let layout = textView.layoutManager, let container = textView.textContainer else { return nil }

        let local = NSPoint(x: point.x - textView.textContainerOrigin.x,
                            y: point.y - textView.textContainerOrigin.y)
        let glyph = layout.glyphIndex(for: local, in: container)
        // TextKit returns the nearest glyph even in the blank margin.
        guard glyph < layout.numberOfGlyphs,
              layout.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1),
                                  in: container).contains(local) else { return nil }
        let index = layout.characterIndexForGlyph(at: glyph)
        let byte = viewportRange.lowerBound + Int64(decoder.byteOffset(forUTF16Offset: index, bias: .leading))

        // A wrapped line can span several 8 KiB windows. Read enough context
        // for a complete JSON string and never follow a clipped URL prefix.
        let limit: Int64 = 64 * 1_024
        let total = delegate.editorDocumentByteCount
        guard byte < total else { return nil }
        let lower = max(0, byte - limit)
        let upper = byte + min(total - byte, limit)
        guard let bytes = try? delegate.editorReadBytes(in: lower..<upper) else { return nil }
        let hit = bytes.startIndex + Int(byte - lower)
        guard bytes.indices.contains(hit) else { return nil }
        func isQuote(_ i: Int) -> Bool {
            guard bytes[i] == 0x22 else { return false }
            var start = i
            while start > bytes.startIndex, bytes[start - 1] == 0x5C { start -= 1 }
            // An escape run crossing the read boundary is ambiguous.
            return (start > bytes.startIndex || lower == 0) && (i - start).isMultiple(of: 2)
        }
        guard let open = bytes.indices[..<hit].last(where: isQuote),
              let close = bytes.indices[hit...].first(where: isQuote), close > hit,
              close - open + 1 <= limit,
              let decoded = try? JSONDecoder().decode(String.self, from: bytes[open...close]) else { return nil }

        // Each JSON escape contributes one UTF-16 unit, including each half
        // of an escaped surrogate pair. A click anywhere in the escape hits it.
        var cursor = open + 1
        var utf16 = 0
        while cursor < hit {
            let byte = bytes[cursor]
            if byte == 0x5C {
                cursor += bytes[cursor + 1] == 0x75 ? 6 : 2
                if cursor <= hit { utf16 += 1 }
            } else {
                if byte & 0xC0 != 0x80 { utf16 += byte >= 0xF0 ? 2 : 1 }
                cursor += 1
            }
        }
        return JSONWebLink.links(in: decoded).first { NSLocationInRange(utf16, $0.range) }?.url
    }

    @discardableResult
    private func invalidateSyntaxAnalysis() -> UInt64 {
        bracketPairs.removeAll()
        if !markedBrackets.isEmpty { updateMatchingBrackets() }
        syntaxGeneration &+= 1
        highlightedRange = nil
        syntaxDebounceWork?.cancel()
        syntaxDebounceWork = nil
        syntaxCancellation?.cancel()
        syntaxCancellation = nil
        return syntaxGeneration
    }

    private func requestSyntaxAnalysis(debounced: Bool) {
        let generation = invalidateSyntaxAnalysis()
        guard debounced else {
            startSyntaxAnalysis(generation: generation)
            return
        }

        let work = DispatchWorkItem { [weak self] in
            guard let self, self.syntaxGeneration == generation else { return }
            self.syntaxDebounceWork = nil
            self.startSyntaxAnalysis(generation: generation)
        }
        syntaxDebounceWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06, execute: work)
    }

    private func refreshVisibleSyntaxIfNeeded(_ visible: Range<Int64>) {
        guard let highlightedRange, !isApplyingSnapshot, !isSynchronizingTextGeometry,
              visible.lowerBound < highlightedRange.lowerBound || visible.upperBound > highlightedRange.upperBound else {
            return
        }
        requestSyntaxAnalysis(debounced: true)
    }

    private func startSyntaxAnalysis(generation: UInt64) {
        guard generation == syntaxGeneration, let editorDelegate else { return }
        let snapshot: DocumentSnapshot
        do {
            snapshot = try editorDelegate.editorSnapshot()
        } catch {
            editorDelegate.editorDidFail(error)
            return
        }
        let cancellation = ViewportSyntaxCancellation()
        syntaxCancellation = cancellation
        let limits = SyntaxLimits(
            maximumSpans: 32_768,
            maximumDiagnostics: 128,
            maximumFoldRanges: 2_048,
            maximumNestingDepth: 512,
            maximumTokenBytes: Self.maximumViewportBytes,
            csvDelimiter: editorDelegate.editorCSVDelimiter
        )
        let input = ViewportSyntaxInput(
            generation: generation,
            data: sourceBytes,
            decoder: decoder,
            snapshot: snapshot,
            baseByteOffset: viewportRange.lowerBound,
            visibleRange: visibleGlobalByteRange,
            documentByteCount: editorDelegate.editorDocumentByteCount,
            fileType: editorDelegate.editorSyntaxFileType,
            limits: limits,
            highlightMatchingBrackets: preferences.highlightMatchingBrackets
        )
        ViewportSyntaxWorker.queue.async { [weak self] in
            guard let output = ViewportSyntaxWorker.analyze(input, cancellation: cancellation),
                  !cancellation.isCancelled else { return }
            DispatchQueue.main.async { [weak self] in
                self?.receiveSyntaxOutput(output, cancellation: cancellation)
            }
        }
    }

    private func receiveSyntaxOutput(
        _ output: ViewportSyntaxOutput,
        cancellation: ViewportSyntaxCancellation
    ) {
        guard !cancellation.isCancelled,
              output.generation == syntaxGeneration,
              output.baseByteOffset == viewportRange.lowerBound,
              output.viewportData.count == sourceBytes.count else { return }
        syntaxCancellation = nil
        highlightedRange = output.highlightedRange
        // The clip may have moved while this result was being prepared.
        refreshVisibleSyntaxIfNeeded(visibleGlobalByteRange)
        guard output.generation == syntaxGeneration else { return }
        editorDelegate?.editorDidDiscoverStructure(
            folds: output.folds,
            viewportData: output.viewportData,
            viewportBaseOffset: output.baseByteOffset
        )
        // A new viewport already has its plain attributes. Resetting every
        // paragraph again discards TextKit's measured height and can scroll
        // a distant selection to the estimated end of the viewport.
        if hasSyntaxDecorations { applyPlainTextAppearance() }
        if preferences.highlightMatchingBrackets {
            bracketPairs = output.bracketPairs
            updateMatchingBrackets()
        }
        applyDecorationBatch(
            output.decorations,
            startingAt: 0,
            generation: output.generation
        )
    }

    private func applyPlainTextAppearance(appearance: NSAppearance? = nil, installingSnapshot: Bool = false) {
        guard let storage = textView.textStorage else { return }
        hasSyntaxDecorations = false
        let appearance = appearance ?? effectiveAppearance
        let font = fontChoice.font(ofSize: fontSize)
        let primary = LighTxtTheme.resolved(LighTxtTheme.primaryText, for: appearance)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .paragraphStyle: paragraphStyle(for: font),
            .foregroundColor: primary
        ]
        textView.typingAttributes = attributes
        if installingSnapshot {
            // Install text and paragraph metrics in one storage edit so a
            // virtual jump never lays out a window twice with different styles.
            storage.setAttributedString(NSAttributedString(string: decoder.text, attributes: attributes))
        } else if storage.length > 0 {
            let fullRange = NSRange(location: 0, length: storage.length)
            storage.setAttributes(attributes, range: fullRange)
            textView.layoutManager?.invalidateDisplay(forCharacterRange: fullRange)
        }
        textView.needsDisplay = true
    }

    private func applyDecorationBatch(
        _ decorations: [ViewportDecoration],
        startingAt start: Int,
        generation: UInt64
    ) {
        guard generation == syntaxGeneration,
              let storage = textView.textStorage,
              storage.length == decoder.utf16Count else { return }
        let end = min(decorations.count, start + Self.decorationBatchSize)
        guard start < end else { return }

        hasSyntaxDecorations = true
        // A batch may have thousands of spans but only a few styles.
        // Resolve installed fonts and dynamic colors once for each style.
        var styles: [SyntaxSemanticKind: [NSAttributedString.Key: Any]] = [:]
        let appearance = effectiveAppearance
        storage.beginEditing()
        for decoration in decorations[start..<end] {
            let location = decoration.utf16Location
            guard location >= 0, location < storage.length else { continue }
            let length = min(decoration.utf16Length, storage.length - location)
            guard length > 0 else { continue }
            let range = NSRange(location: location, length: length)
            switch decoration.kind {
            case .semantic(let kind):
                if let attributes = styles[kind] {
                    storage.addAttributes(attributes, range: range)
                } else {
                    var attributes = SyntaxPalette.attributes(for: kind, appearance: appearance)
                    switch kind {
                    case .heading, .keyword, .key, .tag:
                        attributes[.font] = fontChoice.font(ofSize: fontSize, emphasized: true)
                    default:
                        break
                    }
                    styles[kind] = attributes
                    storage.addAttributes(attributes, range: range)
                }
            case .diagnostic(let message):
                storage.addAttributes([
                    .underlineStyle: NSUnderlineStyle.patternDot.rawValue | NSUnderlineStyle.single.rawValue,
                    .underlineColor: LighTxtTheme.resolved(
                        LighTxtTheme.error,
                        for: effectiveAppearance
                    ),
                    .toolTip: message
                ], range: range)
            }
        }
        storage.endEditing()

        guard end < decorations.count else { return }
        DispatchQueue.main.async { [weak self] in
            self?.applyDecorationBatch(decorations, startingAt: end, generation: generation)
        }
    }

    @objc private func clipBoundsChanged(_ notification: Notification) {
        rulerView.needsDisplay = true
        if !isApplyingSnapshot, !isSynchronizingTextGeometry {
            if leadingHorizontalOrigin == nil {
                leadingHorizontalOrigin = scrollView.contentView.bounds.minX
            }
            rememberedHorizontalOffset = scrollView.contentView.bounds.minX
        }
        let visible = visibleGlobalByteRange
        updateVirtualScroller(visibleOffset: visible.lowerBound)
        editorDelegate?.editorDidExpose(byteRange: visible)
        refreshVisibleSyntaxIfNeeded(visible)
        scheduleRecenterIfNeeded(forceWhenOversized: false)
    }

    private func scheduleRecenterIfNeeded(forceWhenOversized: Bool) {
        guard !isApplyingSnapshot,
              !isSynchronizingTextGeometry,
              !viewportRange.isEmpty else { return }
        let total = editorDelegate?.editorDocumentByteCount ?? 0
        guard viewportRange.lowerBound > 0 || viewportRange.upperBound < total else { return }
        let visible = visibleGlobalByteRange
        let margin = Int64(Double(viewportRange.count) * Self.recenterThreshold)
        let canMoveUp = viewportRange.lowerBound > 0
            && visible.lowerBound - viewportRange.lowerBound < margin
        let canMoveDown = viewportRange.upperBound < total
            && viewportRange.upperBound - visible.upperBound < margin
        guard canMoveUp || canMoveDown || forceWhenOversized else { return }

        // Reuse the pending handoff during wheel momentum. Restarting its
        // timer on every event makes a long scroll stall at the window edge.
        if !forceWhenOversized, let reloadWork, !reloadWork.isCancelled { return }
        reloadWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.reloadWork = nil
            let current = self.visibleGlobalByteRange
            guard forceWhenOversized
                || (canMoveUp && current.lowerBound - self.viewportRange.lowerBound < margin)
                || (canMoveDown && self.viewportRange.upperBound - current.upperBound < margin) else { return }
            self.loadViewport(
                centeredAt: current.lowerBound,
                preferredSelection: self.selectedGlobalByteRange,
                preserving: ViewportScrollAnchor(
                    byteOffset: current.lowerBound,
                    screenOffset: 0,
                    horizontalOffset: self.rememberedHorizontalOffset
                )
            )
        }
        reloadWork = work
        let delay = usesWrappedLongLineViewport ? 0.15 : 0.016
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func updateVirtualScroller(visibleOffset: Int64) {
        let total = max(0, editorDelegate?.editorDocumentByteCount ?? 0)
        guard total > 0 else {
            virtualScroller.doubleValue = 0
            virtualScroller.knobProportion = 1
            virtualScroller.isEnabled = false
            return
        }
        virtualScroller.isEnabled = true
        virtualScroller.doubleValue = min(1, max(0, Double(visibleOffset) / Double(total)))
        let visibleBytes = max(1, visibleGlobalByteRange.count)
        virtualScroller.knobProportion = min(1, max(0.02, Double(visibleBytes) / Double(total)))
    }

    @objc private func virtualScroll(_ sender: NSScroller) {
        guard let delegate = editorDelegate else { return }
        let total = delegate.editorDocumentByteCount
        var value = sender.doubleValue
        let page = Double(max(1, viewportRange.count)) / Double(max(1, total))
        switch sender.hitPart {
        case .decrementLine:
            value -= page / 8
        case .incrementLine:
            value += page / 8
        case .decrementPage:
            value -= page
        case .incrementPage:
            value += page
        default:
            break
        }
        let clampedValue = min(1, max(0, value))
        sender.doubleValue = clampedValue
        let offset = Int64(Double(total) * clampedValue)

        if viewportRange.lowerBound <= offset, offset <= viewportRange.upperBound {
            isApplyingSnapshot = true
            scrollGlobalByteOffset(offset, verticalFraction: 0.5)
            isApplyingSnapshot = false
            let visible = visibleGlobalByteRange
            updateVirtualScroller(visibleOffset: visible.lowerBound)
            delegate.editorDidExpose(byteRange: visible)
            refreshVisibleSyntaxIfNeeded(visible)
            return
        }

        let selection = selectionOutsideViewport
        let anchor = selection.map { _ in
            ViewportScrollAnchor(byteOffset: offset, screenOffset: scrollView.contentSize.height / 2,
                                 horizontalOffset: rememberedHorizontalOffset)
        }
        guard usesWrappedLongLineViewport else {
            loadViewport(centeredAt: offset, preferredSelection: selection, preserving: anchor)
            return
        }

        // Dragging across a huge, unbroken line can otherwise create a fresh
        // wrapped TextKit/compositor surface for every input event faster than
        // WindowServer reclaims the prior one. Keep the thumb responsive while
        // materializing only the last requested destination.
        reloadWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.loadViewport(centeredAt: offset, preferredSelection: selection, preserving: anchor)
        }
        reloadWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }
}

/// Native text selection is limited to the materialized TextKit window.
@MainActor
private final class DocumentSelectionTextView: NSTextView {
    weak var virtualEditor: VirtualTextEditorView?

    override func insertTab(_ sender: Any?) {
        guard let editor = virtualEditor, editor.preferences.insertSpaces, editor.canChangeSelectedText,
              !hasMarkedText(), let string = textStorage?.mutableString else {
            super.insertTab(sender)
            return
        }
        let tab = editor.preferences.tabColumns
        let caret = selectedRange().location
        let start = string.lineRange(for: NSRange(location: caret, length: 0)).location
        var column = 0
        for character in string.substring(with: NSRange(location: start, length: caret - start)) {
            column += character == "\t" ? tab - column % tab : 1
        }
        insertText(String(repeating: " ", count: tab - column % tab), replacementRange: selectedRange())
    }

    override func insertNewline(_ sender: Any?) {
        guard let editor = virtualEditor, editor.preferences.autoIndent, editor.canChangeSelectedText,
              editor.selectionOutsideViewport == nil, !hasMarkedText(), let string = textStorage?.mutableString else {
            super.insertNewline(sender)
            return
        }
        let caret = selectedRange().location
        var start = 0, contents = 0, end = 0
        string.getLineStart(&start, end: &end, contentsEnd: &contents, for: NSRange(location: caret, length: 0))
        var stop = start
        while stop < caret, string.character(at: stop) == 9 || string.character(at: stop) == 32 { stop += 1 }
        let indentation = string.substring(with: NSRange(location: start, length: stop - start))
        if end == contents, start > 0 {
            string.getLineStart(nil, end: &end, contentsEnd: &contents, for: NSRange(location: start - 1, length: 0))
        }
        let newline = end > contents ? string.substring(with: NSRange(location: contents, length: end - contents)) : "\n"
        insertText(newline + indentation, replacementRange: selectedRange())
    }

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        guard let editor = virtualEditor, editor.preferences.highlightCurrentLine,
              editor.selectionOutsideViewport == nil, selectedRange().length == 0,
              let layout = layoutManager, let storage = textStorage else { return }
        let caret = selectedRange().location
        let line: NSRect
        if caret == storage.length, layout.extraLineFragmentTextContainer != nil {
            line = layout.extraLineFragmentRect
        } else {
            guard storage.length > 0 else { return }
            let glyph = layout.glyphIndexForCharacter(at: min(caret, storage.length - 1))
            line = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        }
        LighTxtTheme.resolved(LighTxtTheme.currentLine, for: effectiveAppearance).setFill()
        NSRect(x: rect.minX, y: textContainerOrigin.y + line.minY, width: rect.width, height: line.height)
            .intersection(rect).fill()
    }

    /// Draw markers without inserting characters or changing tab stops,
    /// selection, wrapping, copied text, or byte coordinates.
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let editor = virtualEditor, editor.preferences.showInvisibles,
              let layout = layoutManager, let container = textContainer,
              let string = textStorage?.mutableString, let font else { return }
        let origin = textContainerOrigin
        let clip = dirtyRect.intersection(visibleRect).offsetBy(dx: -origin.x, dy: -origin.y)
        guard !clip.isEmpty else { return }
        let glyphs = layout.glyphRange(forBoundingRect: clip, in: container)
        let width = (" " as NSString).size(withAttributes: [.font: font]).width
        let color = LighTxtTheme.resolved(LighTxtTheme.secondaryText, for: effectiveAppearance).withAlphaComponent(0.65)
        let marks = NSBezierPath()
        var dots = [CGRect]()
        // TextKit's bounding range includes the invisible tail of every
        // wide row. Binary search physical positions only when glyphs are
        // ordered left to right. Mixed-direction rows need individual checks.
        let ascii = editor.decoder.data.count == editor.decoder.utf16Count
        layout.enumerateLineFragments(forGlyphRange: glyphs) { line, used, _, row, _ in
            var visible = row
            if ascii && (used.minX < clip.minX || used.maxX > clip.maxX) {
                func bound(_ x: CGFloat) -> Int {
                    var lower = row.location, upper = NSMaxRange(row)
                    while lower < upper {
                        let middle = lower + (upper - lower) / 2
                        if line.minX + layout.location(forGlyphAt: middle).x < x { lower = middle + 1 }
                        else { upper = middle }
                    }
                    return lower
                }
                let left = bound(clip.minX - width)
                let right = bound(clip.maxX + width)
                visible = NSRange(location: left, length: max(0, right - left))
            }
            guard visible.length > 0 else { return }
            let chars = layout.characterRange(forGlyphRange: visible, actualGlyphRange: nil)
            for i in chars.location..<NSMaxRange(chars) {
                let ch = string.character(at: i)
                guard ch == 32 || ch == 9 || ch == 10 || ch == 13 || ch == 0x85 || ch == 0x2028 || ch == 0x2029 else { continue }
                if ch == 10, i > 0, string.character(at: i - 1) == 13 { continue }
                let glyph = layout.glyphIndexForCharacter(at: i)
                let x = line.minX + layout.location(forGlyphAt: glyph).x
                guard x + width >= clip.minX, x <= clip.maxX else { continue }
                let center = NSPoint(x: x + origin.x + width / 2, y: line.midY + origin.y)
                if ch == 32 {
                    dots.append(NSRect(x: center.x - 1, y: center.y - 1, width: 2, height: 2))
                } else {
                    let dx = (ch == 9 ? 1 : -1) * min(4, width * 0.36)
                    marks.move(to: NSPoint(x: center.x - dx, y: center.y - (ch == 9 ? 0 : 4)))
                    marks.line(to: NSPoint(x: center.x - dx, y: center.y))
                    marks.line(to: NSPoint(x: center.x + dx, y: center.y))
                    marks.line(to: NSPoint(x: center.x, y: center.y - 2))
                    marks.move(to: NSPoint(x: center.x + dx, y: center.y))
                    marks.line(to: NSPoint(x: center.x, y: center.y + 2))
                }
            }
        }
        color.set()
        marks.stroke()
        NSGraphicsContext.current?.cgContext.fill(dots)
    }

    override func moveToBeginningOfDocument(_ sender: Any?) {
        guard let virtualEditor else { super.moveToBeginningOfDocument(sender); return }
        virtualEditor.moveToDocumentBoundary(toEnd: false, extending: false)
    }

    override func moveToEndOfDocument(_ sender: Any?) {
        guard let virtualEditor else { super.moveToEndOfDocument(sender); return }
        virtualEditor.moveToDocumentBoundary(toEnd: true, extending: false)
    }

    override func moveToBeginningOfDocumentAndModifySelection(_ sender: Any?) {
        guard let virtualEditor else { super.moveToBeginningOfDocumentAndModifySelection(sender); return }
        virtualEditor.moveToDocumentBoundary(toEnd: false, extending: true)
    }

    override func moveToEndOfDocumentAndModifySelection(_ sender: Any?) {
        guard let virtualEditor else { super.moveToEndOfDocumentAndModifySelection(sender); return }
        virtualEditor.moveToDocumentBoundary(toEnd: true, extending: true)
    }

    override func selectAll(_ sender: Any?) {
        guard let virtualEditor else { super.selectAll(sender); return }
        virtualEditor.selectEntireDocument()
    }

    override func copy(_ sender: Any?) {
        if !transferSelection(cut: false) { super.copy(sender) }
    }

    override func cut(_ sender: Any?) {
        if !transferSelection(cut: true) { super.cut(sender) }
    }

    override func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if let editor = virtualEditor, editor.selectionOutsideViewport != nil {
            switch item.action {
            case #selector(NSText.copy(_:)): return true
            case #selector(NSText.cut(_:)), #selector(NSText.delete(_:)): return editor.canChangeSelectedText
            default: break
            }
        }
        return super.validateMenuItem(item)
    }

    override func delete(_ sender: Any?) {
        if virtualEditor?.deleteExtendedSelection() != true { super.delete(sender) }
    }

    override func deleteBackward(_ sender: Any?) {
        if virtualEditor?.deleteExtendedSelection() != true { super.deleteBackward(sender) }
    }

    override func deleteForward(_ sender: Any?) {
        if virtualEditor?.deleteExtendedSelection() != true { super.deleteForward(sender) }
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 1, event.modifierFlags.contains(.command),
           let url = virtualEditor?.jsonWebLink(at: convert(event.locationInWindow, from: nil),
                                                modifiers: event.modifierFlags) {
            if !NSWorkspace.shared.open(url) { NSSound.beep() }
            return
        }
        // Clicking the same projected insertion point need not trigger an
        // NSTextView selection notification. The click still cancels a
        // prior off-screen selection before a subsequent destructive edit.
        virtualEditor?.selectionOutsideViewport = nil
        super.mouseDown(with: event)
    }

    override func moveLeft(_ sender: Any?) {
        if !collapseExtendedSelection(toEnd: baseWritingDirection == .rightToLeft) { super.moveLeft(sender) }
    }

    override func moveRight(_ sender: Any?) {
        if !collapseExtendedSelection(toEnd: baseWritingDirection != .rightToLeft) { super.moveRight(sender) }
    }

    private func collapseExtendedSelection(toEnd: Bool) -> Bool {
        guard let editor = virtualEditor, let range = editor.selectionOutsideViewport else { return false }
        let caret = toEnd ? range.upperBound : range.lowerBound
        editor.scrollTo(byteRange: caret..<caret)
        return true
    }

    private func transferSelection(cut: Bool) -> Bool {
        virtualEditor?.transferExtendedSelection(cut: cut) { item in
            let board = NSPasteboard.general
            board.clearContents()
            guard board.writeObjects([item]) else { throw CocoaError(.fileWriteUnknown) }
        } ?? false
    }
}

/// Keep the immutable revision alive across Cut, later edits and window close.
/// The pasteboard requests its UTF-8 payload only when a consumer needs it.
private final class SelectionPasteboardProvider: NSObject, NSPasteboardItemDataProvider {
    let snapshot: DocumentSnapshot
    let range: Range<Int64>

    init(snapshot: DocumentSnapshot, range: Range<Int64>) {
        self.snapshot = snapshot
        self.range = range
    }

    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        do {
            let bytes = try clipboardData()
            guard item.setData(bytes, forType: type) else { throw CocoaError(.fileWriteUnknown) }
        } catch {
            DispatchQueue.main.async { NSApp.presentError(error) }
        }
    }

    private func clipboardData() throws -> Data {
        let chunkSize: Int64 = 1 << 20
        if range.count <= chunkSize { return try snapshot.data(in: range) }
        let directory = FileManager.default.temporaryDirectory
        let url = directory.appendingPathComponent("LighTxt-clipboard-" + UUID().uuidString)
        guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        defer { try? FileManager.default.removeItem(at: url) }
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        var offset = range.lowerBound
        while offset < range.upperBound {
            let end = offset + min(chunkSize, range.upperBound - offset)
            try file.write(contentsOf: snapshot.data(in: offset..<end))
            offset = end
        }
        return try Data(contentsOf: url, options: .alwaysMapped)
    }
}

@MainActor
private final class ViewportLineNumberRuler: NSRulerView {
    var viewportStartLine: Int64 = 1
    var viewportStartsAtLineBoundary = true
    var font = LighTxtTheme.gutterFont

    override init(scrollView: NSScrollView?, orientation: NSRulerView.Orientation) {
        super.init(scrollView: scrollView, orientation: orientation)
        clientView = scrollView?.documentView
        ruleThickness = 56
        wantsLayer = true
        layer?.masksToBounds = true
        applyResolvedAppearance(effectiveAppearance)
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyResolvedAppearance(effectiveAppearance)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyResolvedAppearance(effectiveAppearance)
    }

    func applyResolvedAppearance(_ appearance: NSAppearance) {
        layer?.backgroundColor = LighTxtTheme.resolved(
            LighTxtTheme.gutterBackground,
            for: appearance
        ).cgColor
        needsDisplay = true
    }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        let clippedRect = bounds.intersection(rect)
        guard !clippedRect.isEmpty else { return }
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: bounds).addClip()
        defer { NSGraphicsContext.restoreGraphicsState() }

        guard let textView = scrollView?.documentView as? DocumentSelectionTextView,
              let decoder = textView.virtualEditor?.decoder,
              let layoutManager = textView.layoutManager,
              let textContainer = textView.textContainer else { return }

        let appearance = effectiveAppearance
        LighTxtTheme.resolved(LighTxtTheme.gutterBackground, for: appearance).setFill()
        clippedRect.fill()
        LighTxtTheme.resolved(LighTxtTheme.separator, for: appearance).setStroke()
        let border = NSBezierPath()
        border.move(to: NSPoint(x: bounds.maxX - 0.5, y: bounds.minY))
        border.line(to: NSPoint(x: bounds.maxX - 0.5, y: bounds.maxY))
        border.stroke()

        let visibleRect = scrollView?.contentView.bounds ?? .zero
        let glyphRange = layoutManager.glyphRange(forBoundingRect: visibleRect, in: textContainer)
        let characterRange = layoutManager.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
        let string = textView.string as NSString
        var location = characterRange.location
        if location > 0 {
            location = string.lineRange(for: NSRange(location: location, length: 0)).location
        }
        var line = viewportStartLine + Int64(decoder.lineBreakCount(beforeUTF16Offset: location))
        let end = min(string.length, NSMaxRange(characterRange) + 1)
        while location <= end, location < string.length {
            let lineRange = string.lineRange(for: NSRange(location: location, length: 0))
            let glyph = layoutManager.glyphRange(forCharacterRange: NSRange(location: location, length: 0), actualCharacterRange: nil)
            let fragment = layoutManager.lineFragmentRect(forGlyphAt: min(glyph.location, max(0, layoutManager.numberOfGlyphs - 1)), effectiveRange: nil)
            let y = fragment.minY + textView.textContainerOrigin.y - visibleRect.minY
            let label = line.formatted() as NSString
            let attributes: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: LighTxtTheme.resolved(
                    LighTxtTheme.secondaryText,
                    for: appearance
                )
            ]
            let size = label.size(withAttributes: attributes)
            label.draw(at: NSPoint(x: bounds.width - size.width - 9, y: y + 1), withAttributes: attributes)
            line += 1
            let next = NSMaxRange(lineRange)
            guard next > location else { break }
            location = next
        }

        if !viewportStartsAtLineBoundary {
            let continuation = "·" as NSString
            continuation.draw(
                at: NSPoint(x: 7, y: 4),
                withAttributes: [
                    .font: font,
                    .foregroundColor: LighTxtTheme.resolved(
                        LighTxtTheme.accent,
                        for: appearance
                    )
                ]
            )
        }
    }
}

struct ViewportUTF8Map: Sendable {
    enum Bias: Sendable { case leading, trailing }

    struct Checkpoint: Sendable {
        let byte: Int
        let utf16: Int
        let lineBreaks: Int
    }

    let data: Data
    let text: String
    let checkpoints: [Checkpoint]
    let utf16Count: Int

    init(data: Data) {
        self.data = data
        self.text = String(decoding: data, as: UTF8.self)
        var built: [Checkpoint] = [Checkpoint(byte: 0, utf16: 0, lineBreaks: 0)]
        built.reserveCapacity(max(1, data.count / 2_048))
        var byte = 0
        var utf16 = 0
        var lineBreaks = 0
        var nextCheckpoint = 2_048
        data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            while byte < bytes.count {
                let decoded = Self.decode(bytes, at: byte)
                if Self.endsLine(decoded.scalar, at: byte, in: bytes) { lineBreaks += 1 }
                byte += decoded.length
                utf16 += decoded.scalar > 0xFFFF ? 2 : 1
                if byte >= nextCheckpoint {
                    built.append(Checkpoint(byte: byte, utf16: utf16, lineBreaks: lineBreaks))
                    nextCheckpoint = byte + 2_048
                }
            }
        }
        if built.last?.byte != data.count {
            built.append(Checkpoint(byte: data.count, utf16: utf16, lineBreaks: lineBreaks))
        }
        self.checkpoints = built
        self.utf16Count = (text as NSString).length
    }

    func byteOffset(forUTF16Offset requested: Int, bias: Bias) -> Int {
        let target = min(max(0, requested), utf16Count)
        if data.count == utf16Count { return target }
        let checkpoint = checkpoint(atOrBeforeUTF16Offset: target)
        var byte = checkpoint.byte
        var utf16 = checkpoint.utf16
        data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            while byte < bytes.count, utf16 < target {
                let decoded = Self.decode(bytes, at: byte)
                let units = decoded.scalar > 0xFFFF ? 2 : 1
                if utf16 + units > target {
                    if bias == .trailing { byte += decoded.length }
                    utf16 = target
                    break
                }
                byte += decoded.length
                utf16 += units
            }
        }
        return min(data.count, byte)
    }

    func utf16Offset(forByteOffset requested: Int, bias: Bias) -> Int {
        let target = min(max(0, requested), data.count)
        if data.count == utf16Count { return target }
        let checkpoint = checkpoint(atOrBeforeByteOffset: target)
        var byte = checkpoint.byte
        var utf16 = checkpoint.utf16
        data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            while byte < bytes.count, byte < target {
                let decoded = Self.decode(bytes, at: byte)
                if byte + decoded.length > target {
                    if bias == .trailing { utf16 += decoded.scalar > 0xFFFF ? 2 : 1 }
                    byte = target
                    break
                }
                byte += decoded.length
                utf16 += decoded.scalar > 0xFFFF ? 2 : 1
            }
        }
        return min(utf16Count, utf16)
    }

    // Count only the fragment since the preceding checkpoint, even when
    // scrolling near the end of a viewport containing thousands of lines.
    func lineBreakCount(beforeUTF16Offset requested: Int) -> Int {
        let target = min(max(0, requested), utf16Count)
        let checkpoint = checkpoint(atOrBeforeUTF16Offset: target)
        var lines = checkpoint.lineBreaks
        var byte = checkpoint.byte
        var utf16 = checkpoint.utf16
        data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            while byte < bytes.count, utf16 < target {
                let decoded = Self.decode(bytes, at: byte)
                if Self.endsLine(decoded.scalar, at: byte, in: bytes) { lines += 1 }
                byte += decoded.length
                utf16 += decoded.scalar > 0xFFFF ? 2 : 1
            }
        }
        return lines
    }

    // Match NSString.lineRange, counting CRLF only at the LF even when
    // the two bytes fall on opposite sides of a checkpoint.
    private static func endsLine(_ scalar: UInt32, at byte: Int, in bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        switch scalar {
        case 0x0A, 0x85, 0x2028, 0x2029: return true
        case 0x0D: return byte + 1 == bytes.count || bytes[byte + 1] != 0x0A
        default: return false
        }
    }

    private func checkpoint(atOrBeforeUTF16Offset target: Int) -> Checkpoint {
        var lower = 0
        var upper = checkpoints.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if checkpoints[middle].utf16 <= target {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        return checkpoints[max(0, lower - 1)]
    }

    private func checkpoint(atOrBeforeByteOffset target: Int) -> Checkpoint {
        var lower = 0
        var upper = checkpoints.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if checkpoints[middle].byte <= target {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        return checkpoints[max(0, lower - 1)]
    }

    private static func decode(_ bytes: UnsafeBufferPointer<UInt8>, at index: Int) -> (scalar: UInt32, length: Int) {
        let first = bytes[index]
        if first < 0x80 { return (UInt32(first), 1) }
        let expectedLength: Int
        let accumulator: UInt32
        switch first {
        case 0xC2...0xDF: expectedLength = 2; accumulator = UInt32(first & 0x1F)
        case 0xE0...0xEF: expectedLength = 3; accumulator = UInt32(first & 0x0F)
        case 0xF0...0xF4: expectedLength = 4; accumulator = UInt32(first & 0x07)
        default: return (0xFFFD, 1)
        }

        // Match Swift's UTF-8 decoder's "maximal subpart" replacement
        // behavior exactly. A truncated but otherwise valid prefix becomes
        // one U+FFFD, so byte/UTF-16 coordinates remain aligned with the
        // String shown by TextKit even for malformed source files.
        guard index + 1 < bytes.count else { return (0xFFFD, 1) }
        let second = bytes[index + 1]
        let validSecond: Bool
        switch first {
        case 0xE0: validSecond = (0xA0...0xBF).contains(second)
        case 0xED: validSecond = (0x80...0x9F).contains(second)
        case 0xF0: validSecond = (0x90...0xBF).contains(second)
        case 0xF4: validSecond = (0x80...0x8F).contains(second)
        default: validSecond = (0x80...0xBF).contains(second)
        }
        guard validSecond else { return (0xFFFD, 1) }

        var scalar = accumulator
        scalar = (scalar << 6) | UInt32(second & 0x3F)
        if expectedLength == 2 { return (scalar, 2) }

        guard index + 2 < bytes.count else { return (0xFFFD, 2) }
        let third = bytes[index + 2]
        guard (0x80...0xBF).contains(third) else { return (0xFFFD, 2) }
        scalar = (scalar << 6) | UInt32(third & 0x3F)
        if expectedLength == 3 { return (scalar, 3) }

        guard index + 3 < bytes.count else { return (0xFFFD, 3) }
        let fourth = bytes[index + 3]
        guard (0x80...0xBF).contains(fourth) else { return (0xFFFD, 3) }
        scalar = (scalar << 6) | UInt32(fourth & 0x3F)
        return (scalar, 4)
    }
}
