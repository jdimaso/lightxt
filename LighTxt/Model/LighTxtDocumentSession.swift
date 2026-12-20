import AppKit
import Foundation

@MainActor
final class LighTxtDocumentSession: VirtualTextEditorDelegate, CSVMutationEditorDelegate {
    private nonisolated struct RecoveryTransaction: Sendable {
        static let maximumHistoryBytes = 8 << 20
        static let maximumHistoryReferences = 4_096
        static let maximumHistoryTransactions = 512

        let forward: [RecoveryPendingEdit]
        let inverse: [RecoveryPendingEdit]?
        let payloadBytes: Int

        var referenceCount: Int { forward.count + (inverse?.count ?? 0) }
    }

    struct Callbacks {
        var documentChanged: ((Int64, Bool) -> Void)?
        var selectionChanged: ((Range<Int64>, Int64, Int) -> Void)?
        var editorViewportChanged: ((Range<Int64>, Int64) -> Void)?
        var searchRangeExposed: ((Range<Int64>) -> Void)?
        var statusChanged: ((String, Bool, Bool) -> Void)?
        var matchChanged: ((SearchMatch?) -> Void)?
        var findAllCompleted: ((SearchSummary) -> Void)?
        var searchResultsInvalidated: (() -> Void)?
        var structureChanged: (([SyntaxFoldRange], Data, Int64, SyntaxFileType) -> Void)?
        var accessStateChanged: (() -> Void)?
        var error: ((Error) -> Void)?
    }

    private(set) var engine: FileBackedPieceTable
    private(set) var syntaxFileType: SyntaxFileType
    private(set) var sampledDetection: SampledDocumentDetection?
    /// Encoding of the file selected by the user before any working-copy conversion.
    private(set) var sourceTextEncoding: DocumentTextEncoding
    /// Encoding of the bytes currently owned by `engine`.
    private(set) var textEncoding: DocumentTextEncoding
    private(set) var delimitedTextDelimiter: DelimitedTextDelimiter
    private(set) var reopenOptions: DocumentOpenOptions
    private(set) var sourceURL: URL?
    private(set) var originalSourceURL: URL?
    private(set) var isScratchDocument: Bool
    /// The bounded prefix was not valid in any supported Unicode encoding.
    /// Keep the original bytes viewable but immutable until the user makes an
    /// explicit, strictly validated Open As choice.
    private(set) var hasUnresolvedSourceEncoding: Bool
    /// Automatic detection samples only a bounded prefix. Files larger than
    /// that prefix remain immutable until a bounded background pass verifies
    /// the exact snapshot that the editor opened.
    private(set) var isSourceEncodingValidationPending: Bool
    /// An editing preference, independent of format and encoding restrictions.
    /// New, converted and recovered working copies stay writable.
    private(set) var isUserReadOnly = false
    private var scratchBackingURL: URL?
    private var transcodedScratchFile: UnicodeScratchFile?
    private var sourceEncodingValidationCancellation: CancellationToken?
    private var requiresDestinationSave = false
    private var infersUntitledSaveFormat = false
    var callbacks = Callbacks()

    private(set) var currentMatch: SearchMatch?
    private(set) var searchQuery = ""
    private(set) var searchUsesRegularExpression = false
    private(set) var searchIsCaseSensitive = false
    private(set) var searchMatchesWholeWords = false
    private(set) var isBulkEditing = false
    private(set) var isMutationSuspended = false
    var isSavingToNewDestination = false {
        didSet {
            if oldValue != isSavingToNewDestination { callbacks.accessStateChanged?() }
        }
    }

    private var lineIndex: SparseUTF8LineIndex
    private var lineIndexCancellation = CancellationToken()
    private var lineIndexWarmupWork: DispatchWorkItem?
    private var lineLookupCancellation: CancellationToken?
    private var lineIndexResidentStateWasPurged = false
    private var bulkCancellation: CancellationToken?
    private var estimatedBytesPerLine: Double = 80
    private var lastSelection: Range<Int64> = 0..<0
    private var recoveryCoordinator: DocumentRecoveryCoordinator?
    private var recoveredDocumentHandle: RecoveredDocument?
    private var recoveryUndoTransactions: [RecoveryTransaction] = []
    private var recoveryRedoTransactions: [RecoveryTransaction] = []
    private var recoveryPausedUntilSave = false
    private(set) var restoredRecoveryMetadata: RecoveryMetadata?
    private lazy var searchController = DocumentSearchController { [unowned self] in self.engine }

    /// Preparation is independent of AppKit. The selected source descriptor
    /// and any completed conversion remain owned by this value until installation.
    nonisolated struct PreparedOpen: Sendable {
        let url: URL
        let options: DocumentOpenOptions
        let engine: FileBackedPieceTable
        let snapshot: DocumentSnapshot
        let scratch: UnicodeScratchFile?
        let detection: SampledDocumentDetection
        let sourceEncoding: DocumentTextEncoding
        let syntaxFileType: SyntaxFileType
        let unresolvedEncoding: Bool
        let needsValidation: Bool

        init(
            url: URL,
            options: DocumentOpenOptions,
            cancellation: CancellationToken? = nil,
            progress: ((UnicodeTranscodingProgress) -> Void)? = nil
        ) throws {
            if cancellation?.isCancelled == true { throw CancellationError() }
            self.url = url
            self.options = options
            let source = try FileBackedPieceTable(opening: url)
            let original = try source.snapshot()
            let sampleEnd = min(original.byteCount, Int64(SampledDocumentDetector.maximumSampleByteCount))
            let sample = try original.data(in: 0..<sampleEnd)
            var unresolved = false
            let convert: Bool
            let sourceDetection: SampledDocumentDetection?
            switch options.encoding {
            case .automatic:
                let classified = SampledDocumentDetector.detect(sample: sample, fileName: url.lastPathComponent)
                sourceDetection = classified
                let inferred = classified.textEncoding.encoding
                sourceEncoding = inferred ?? .utf8
                unresolved = inferred == nil
                convert = sourceEncoding != .utf8
            case .fileBackedUTF8:
                sourceDetection = nil
                sourceEncoding = .utf8
                convert = false
            case .explicit(let encoding):
                sourceDetection = nil
                sourceEncoding = encoding
                convert = true
            }
            let openedSample: Data
            if convert {
                let converted = try StreamingUnicodeTranscoder.transcodeFileToUTF8(
                    at: url, sourceEncoding: sourceEncoding, cancellation: cancellation, progress: progress
                )
                scratch = converted
                engine = try FileBackedPieceTable(opening: converted.fileURL)
                snapshot = try engine.snapshot()
                let end = min(snapshot.byteCount, Int64(SampledDocumentDetector.maximumSampleByteCount))
                openedSample = try snapshot.data(in: 0..<end)
                detection = SampledDocumentDetector.detect(
                    sample: openedSample, fileName: url.lastPathComponent, assuming: .utf8
                )
            } else {
                engine = source
                snapshot = original
                scratch = nil
                openedSample = sample
                detection = sourceDetection ?? SampledDocumentDetector.detect(
                    sample: sample, fileName: url.lastPathComponent, assuming: .utf8
                )
                if !unresolved, sampleEnd == original.byteCount {
                    unresolved = String(data: sample, encoding: .utf8) == nil
                }
            }
            syntaxFileType = options.format.syntaxFileType ?? detection.resolvedSyntaxFileType(
                forPathExtension: url.pathExtension,
                parquetMagicDetected: sourceEncoding == .utf8 && openedSample.starts(with: "PAR1".utf8)
            )
            unresolvedEncoding = syntaxFileType != .parquet && unresolved
            needsValidation = syntaxFileType != .parquet && !convert && !unresolved
                && sampleEnd < original.byteCount
            if cancellation?.isCancelled == true { throw CancellationError() }
        }
    }

    convenience init(
        opening url: URL,
        isScratch: Bool = false,
        openOptions: DocumentOpenOptions = DocumentOpenOptions()
    ) throws {
        try self.init(prepared: PreparedOpen(url: url, options: openOptions), isScratch: isScratch)
    }

    init(prepared: PreparedOpen, isScratch: Bool = false) throws {
        let snapshot = prepared.snapshot
        engine = prepared.engine
        originalSourceURL = prepared.url
        sourceURL = prepared.scratch == nil ? prepared.url : nil
        isScratchDocument = isScratch || prepared.scratch != nil
        scratchBackingURL = isScratch && prepared.scratch == nil ? prepared.url : nil
        transcodedScratchFile = prepared.scratch
        requiresDestinationSave = prepared.scratch != nil
        hasUnresolvedSourceEncoding = prepared.unresolvedEncoding
        isSourceEncodingValidationPending = prepared.needsValidation
        sampledDetection = prepared.detection
        sourceTextEncoding = prepared.sourceEncoding
        textEncoding = .utf8
        reopenOptions = prepared.options
        syntaxFileType = prepared.syntaxFileType
        isUserReadOnly = !isScratchDocument && syntaxFileType != .parquet
            && LighTxtSettings.shared.files.readOnly
        if case .delimitedText(let delimiter) = prepared.options.format {
            delimitedTextDelimiter = delimiter
        } else {
            delimitedTextDelimiter = prepared.detection.resolvedDelimitedTextDelimiter(
                forPathExtension: prepared.url.pathExtension
            )
        }
        lineIndex = try SparseUTF8LineIndex(
            byteCount: snapshot.byteCount,
            sourceRevision: snapshot.revision,
            reader: { range in try snapshot.data(in: range) }
        )
        if syntaxFileType != .parquet {
            startBackgroundLineScan(maximumWarmupChunks: 8)
        }
        if isSourceEncodingValidationPending {
            startSourceEncodingValidation(snapshots: [snapshot])
        } else {
            configureRecoveryCoordinator(isUntitled: requiresDestinationSave)
        }
    }

    /// Untitled session that requires no scratch inode. It remains fully
    /// editable and can be persisted through an explicit Save As.
    init(memoryOnlyEmptyDocument: Void = ()) {
        let emptyEngine = FileBackedPieceTable(empty: .init())
        self.engine = emptyEngine
        self.sourceURL = nil
        self.originalSourceURL = nil
        self.isScratchDocument = true
        self.scratchBackingURL = nil
        self.transcodedScratchFile = nil
        self.hasUnresolvedSourceEncoding = false
        self.isSourceEncodingValidationPending = false
        self.syntaxFileType = .plainText
        self.sampledDetection = nil
        self.sourceTextEncoding = .utf8
        self.textEncoding = .utf8
        self.delimitedTextDelimiter = .comma
        self.reopenOptions = .defaultUntitled
        self.infersUntitledSaveFormat = true
        self.lineIndex = SparseUTF8LineIndex(emptySourceRevision: 0)
        configureRecoveryCoordinator(isUntitled: true)
    }

    init(recovering recovered: RecoveredDocument, asCopy: Bool = false) throws {
        let engine = recovered.engine
        let snapshot = try engine.snapshot()
        let sample = try snapshot.data(in: 0..<min(snapshot.byteCount, 64 << 10))
        let metadata = recovered.entry.metadata
        let isUntitled = recovered.entry.requiresUntitledRecovery || metadata.task?.values["untitled"] == "true"
        let recoveredType = metadata.task?.fileType.flatMap(SyntaxFileType.init(rawValue:))

        // Recovery replay can change the leading bytes. Classify the immutable
        // base separately so a journal edit cannot hide an originally unknown
        // encoding and thereby authorize an in-place save.
        let baseSnapshot: DocumentSnapshot?
        let baseSample: Data?
        if isUntitled {
            baseSnapshot = nil
            baseSample = nil
        } else {
            let baseEngine = try FileBackedPieceTable(opening: recovered.entry.baseURL)
            let pristine = try baseEngine.snapshot()
            baseSnapshot = pristine
            baseSample = try pristine.data(in: 0..<min(pristine.byteCount, 64 << 10))
            baseEngine.close()
        }

        let recoveredSyntax = recoveredType
            ?? SyntaxFileTypeDetector.detect(url: recovered.entry.baseURL, sample: sample)
        let detection = SampledDocumentDetector.detect(
            sample: sample,
            fileName: metadata.task?.displayName ?? recovered.entry.baseURL.lastPathComponent
        )
        let baseDetection = baseSample.map {
            SampledDocumentDetector.detect(
                sample: $0,
                fileName: recovered.entry.baseURL.lastPathComponent
            )
        }
        let recoveredSmallSnapshotIsInvalid = snapshot.byteCount <= Int64(sample.count)
            && (try? StreamingUnicodeTranscoder.validateUTF8(snapshot: snapshot)) == nil
        let baseSmallSnapshotIsInvalid = baseSnapshot.map { pristine in
            pristine.byteCount <= Int64(baseSample?.count ?? 0)
                && (try? StreamingUnicodeTranscoder.validateUTF8(snapshot: pristine)) == nil
        } ?? false
        let recoveredDelimiter: DelimitedTextDelimiter
        if let raw = metadata.task?.values["delimiter"],
           let byte = UInt8(raw),
           let delimiter = DelimitedTextDelimiter(rawValue: byte) {
            recoveredDelimiter = delimiter
        } else {
            recoveredDelimiter = detection.tableDialect?.delimiter ?? .comma
        }

        self.engine = engine
        self.syntaxFileType = recoveredSyntax
        self.sampledDetection = detection
        self.sourceTextEncoding = .utf8
        self.textEncoding = .utf8
        self.delimitedTextDelimiter = recoveredDelimiter
        self.reopenOptions = DocumentOpenOptions(
            format: Self.openAsFormat(
                for: recoveredSyntax,
                delimiter: recoveredDelimiter
            ),
            encoding: isUntitled || asCopy ? .explicit(.utf8) : .fileBackedUTF8
        )
        self.sourceURL = isUntitled || asCopy ? nil : recovered.entry.baseURL
        self.originalSourceURL = isUntitled || asCopy ? nil : recovered.entry.baseURL
        self.isScratchDocument = isUntitled || asCopy
        self.scratchBackingURL = nil
        self.transcodedScratchFile = nil
        let baseEncodingIsUnresolved = baseDetection.map {
            $0.textEncoding.encoding == nil
        } ?? false
        self.hasUnresolvedSourceEncoding = recoveredSyntax != .parquet
            && (detection.textEncoding.encoding == nil
                || baseEncodingIsUnresolved
                || recoveredSmallSnapshotIsInvalid
                || baseSmallSnapshotIsInvalid)
        let baseNeedsValidation = baseSnapshot.map {
            $0.byteCount > Int64(baseSample?.count ?? 0)
        } ?? false
        self.isSourceEncodingValidationPending = recoveredSyntax != .parquet
            && !hasUnresolvedSourceEncoding
            && (snapshot.byteCount > Int64(sample.count) || baseNeedsValidation)
        self.requiresDestinationSave = isUntitled || asCopy
        self.infersUntitledSaveFormat = isUntitled
        self.lineIndex = try SparseUTF8LineIndex(
            byteCount: snapshot.byteCount,
            sourceRevision: snapshot.revision,
            reader: { range in try snapshot.data(in: range) }
        )
        self.recoveredDocumentHandle = recovered
        self.restoredRecoveryMetadata = metadata
        self.recoveryCoordinator = try? DocumentRecoveryCoordinator(resuming: recovered)
        self.recoveryCoordinator?.onFailure = { [weak self] error in
            self?.handleRecoveryFailure(error)
        }
        if syntaxFileType != .parquet {
            startBackgroundLineScan(maximumWarmupChunks: 8)
        }
        if isSourceEncodingValidationPending {
            startSourceEncodingValidation(
                snapshots: [baseSnapshot, snapshot].compactMap { $0 }
            )
        }
    }

    deinit {
        lineIndexWarmupWork?.cancel()
        lineIndexCancellation.cancel()
        sourceEncodingValidationCancellation?.cancel()
        engine.close()
        if let scratchBackingURL {
            try? FileManager.default.removeItem(at: scratchBackingURL)
        }
    }

    var editorDocumentByteCount: Int64 { engine.byteCount }
    var editorAllowsTextMutation: Bool { !isReadOnly && !isMutationSuspended && !isBulkEditing }
    var editorSyntaxFileType: SyntaxFileType { syntaxFileType }
    var editorCSVDelimiter: UInt8 { delimitedTextDelimiter.rawValue }
    var byteCount: Int64 { engine.byteCount }
    var isEdited: Bool { engine.hasUnsavedChanges || requiresDestinationSave || isBulkEditing }
    var canUndo: Bool { !isReadOnly && !isMutationSuspended && !isBulkEditing && engine.canUndo }
    var canRedo: Bool { !isReadOnly && !isMutationSuspended && !isBulkEditing && engine.canRedo }
    var totalLineCount: Int64? { lineIndex.totalLineCount }

    /// Drops only line-navigation checkpoints. The piece table, unsaved edit
    /// segments, undo history, selection, and recovery journal remain owned by
    /// the session, so this is safe for dirty inactive documents.
    @discardableResult
    func purgeRebuildableResidentMemory() -> Int {
        guard !lineIndexResidentStateWasPurged else { return 0 }
        lineIndexWarmupWork?.cancel()
        lineIndexWarmupWork = nil
        lineIndexCancellation.cancel()
        lineIndexCancellation = CancellationToken()
        lineLookupCancellation?.cancel()
        lineLookupCancellation = nil
        lineIndexResidentStateWasPurged = true
        return lineIndex.purgeRebuildableResidentMemory()
    }

    /// Warms one bounded chunk after an inactive document becomes key again.
    /// Exact line requests remain available even before this opportunistic
    /// warmup finishes because the sparse index rebuilds lazily.
    func reactivateAfterResidentPurge() {
        guard lineIndexResidentStateWasPurged else { return }
        lineIndexResidentStateWasPurged = false
        guard syntaxFileType != .parquet, lineIndex.progress.totalByteCount > 0 else { return }
        startBackgroundLineScan(maximumWarmupChunks: 1)
    }
    /// A voluntary lock leaves Source, Find, Prettify and navigation available.
    var canAccessSource: Bool {
        syntaxFileType != .parquet && !isSavingToNewDestination && isSourceTextValidated
    }
    var isReadOnly: Bool { isUserReadOnly || !canAccessSource }

    /// Never lock out a pending Save or change access during a transaction.
    var canChangeReadOnly: Bool {
        !isScratchDocument && syntaxFileType != .parquet && !hasUnresolvedSourceEncoding
            && !isSavingToNewDestination && !isMutationSuspended && !isEdited
    }

    func setUserReadOnly(_ enabled: Bool) {
        guard canChangeReadOnly, enabled != isUserReadOnly else { return }
        isUserReadOnly = enabled
        if !enabled { configureRecoveryCoordinator(isUntitled: false) }
        callbacks.accessStateChanged?()
    }

    var readOnlyError: LighTxtSessionError {
        if isSavingToNewDestination { return .saveInProgress }
        if isSourceEncodingValidationPending { return .textEncodingValidationInProgress }
        if isUserReadOnly && !hasUnresolvedSourceEncoding { return .editingLocked }
        return hasUnresolvedSourceEncoding ? .unresolvedTextEncoding : .readOnlyDocument
    }
    var readOnlyNotice: String? {
        if isSavingToNewDestination { return "Editing will resume when Save As finishes." }
        if isSourceEncodingValidationPending {
            return "Checking the complete file’s UTF-8 encoding before enabling edits…"
        }
        guard hasUnresolvedSourceEncoding else { return nil }
        return "Encoding couldn’t be identified. Opened read-only; original bytes are unchanged. Use File > Open As… to choose an encoding."
    }
    var readOnlyNoticeIsError: Bool { hasUnresolvedSourceEncoding }
    var isSourceTextValidated: Bool {
        !hasUnresolvedSourceEncoding && !isSourceEncodingValidationPending
    }
    var needsSaveAsDestination: Bool { requiresDestinationSave }
    var preferredSavePathExtension: String {
        syntaxFileType == .csv
            ? delimitedTextDelimiter.preferredPathExtension
            : syntaxFileType.preferredPathExtension
    }

    /// Re-samples only the bounded prefix before the first Save As. This keeps
    /// typing free of background classifiers while still choosing an accurate
    /// extension for an untitled document.
    func prepareUntitledSaveSuggestion() -> String {
        guard sourceURL == nil || isScratchDocument else {
            return preferredSavePathExtension
        }
        guard infersUntitledSaveFormat else { return preferredSavePathExtension }
        do {
            let snapshot = try engine.snapshot()
            let sample = try snapshot.data(in: 0..<min(snapshot.byteCount, 64 << 10))
            let detection = SampledDocumentDetector.detect(sample: sample)
            sampledDetection = detection
            syntaxFileType = detection.syntaxFileType
            if let delimiter = detection.tableDialect?.delimiter {
                delimitedTextDelimiter = delimiter
            }
            reopenOptions.format = Self.openAsFormat(
                for: syntaxFileType,
                delimiter: delimitedTextDelimiter
            )
            callbacks.documentChanged?(engine.byteCount, isEdited)
            return preferredSavePathExtension
        } catch {
            return DocumentOpenAsFormat.defaultUntitledPathExtension
        }
    }

    func setDelimitedTextDelimiter(_ delimiter: DelimitedTextDelimiter) {
        guard delimitedTextDelimiter != delimiter else { return }
        delimitedTextDelimiter = delimiter
        if syntaxFileType == .csv {
            reopenOptions.format = .delimitedText(delimiter)
        }
    }

    func editorSnapshot() throws -> DocumentSnapshot {
        try engine.snapshot()
    }

    func editorReadBytes(in range: Range<Int64>) throws -> Data {
        try engine.snapshot().data(in: range)
    }

    func editorReplaceBytes(in range: Range<Int64>, with bytes: Data) throws {
        guard !isReadOnly else { throw readOnlyError }
        guard !isMutationSuspended else {
            throw LighTxtSessionError.documentNavigationInProgress
        }
        guard !isBulkEditing else { throw LighTxtSessionError.bulkOperationInProgress }
        let snapshot = try engine.snapshot()
        try engine.replace(byteRange: range, with: bytes)
        recordRecoveryTransaction(
            Self.makeRecoveryTransaction(
                edits: [ByteEdit(byteRange: range, replacement: bytes)],
                snapshot: snapshot
            )
        )
    }

    func editorApplyCSVRowEdits(
        _ edits: [ByteEdit],
        replacing snapshot: DocumentSnapshot,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        let meaningfulEdits = edits.filter {
            !$0.byteRange.isEmpty || !$0.replacement.isEmpty
        }
        guard !meaningfulEdits.isEmpty else {
            completion(.success(()))
            return
        }
        let token: CancellationToken
        do {
            token = try beginCSVMutation(status: "Updating CSV rows…")
        } catch {
            completion(.failure(error))
            return
        }
        let engine = self.engine

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result: Result<RecoveryTransaction?, Error>
            do {
                if token.isCancelled { throw CancellationError() }
                try engine.replaceAtomically(
                    edits: meaningfulEdits,
                    replacing: snapshot,
                    cancellation: { token.isCancelled }
                )
                result = .success(Self.makeRecoveryTransaction(edits: meaningfulEdits, snapshot: snapshot))
            } catch {
                result = .failure(error)
            }

            DispatchQueue.main.async { [weak self] in
                guard let self, self.bulkCancellation === token else { return }
                self.bulkCancellation = nil
                self.isBulkEditing = false
                switch result {
                case .success(let recoveryTransaction):
                    self.recordRecoveryTransaction(recoveryTransaction)
                    self.finishSuccessfulCSVMutation(
                        status: meaningfulEdits.count == 1
                            ? "Updated 1 CSV row"
                            : "Updated \(meaningfulEdits.count.formatted()) CSV rows"
                    )
                    completion(.success(()))
                case .failure(let error as CancellationError):
                    _ = error
                    self.finishCancelledCSVMutation(status: "CSV row update cancelled")
                    completion(.failure(CancellationError()))
                case .failure(let error):
                    self.finishFailedCSVMutation(error)
                    completion(.failure(error))
                }
            }
        }
    }

    func editorApplyCSVColumnMutation(
        _ mutation: CSVColumnMutation,
        snapshot: DocumentSnapshot,
        index: CSVRowIndex,
        progress: @escaping (CSVColumnRewriteProgress) -> Void,
        completion: @escaping (Result<CSVColumnRewriteResult, Error>) -> Void
    ) {
        let token: CancellationToken
        do {
            token = try beginCSVMutation(status: "Updating CSV column…")
        } catch {
            completion(.failure(error))
            return
        }
        let engine = self.engine

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var lastProgressUpdate = CFAbsoluteTimeGetCurrent() - 1
            let reportProgress: (CSVColumnRewriteProgress) -> Void = { update in
                let now = CFAbsoluteTimeGetCurrent()
                guard now - lastProgressUpdate >= 0.10
                        || update.fractionCompleted >= 1 else { return }
                lastProgressUpdate = now
                DispatchQueue.main.async { [weak self] in
                    guard let self,
                          self.bulkCancellation === token,
                          !token.isCancelled else { return }
                    progress(update)
                }
            }
            let result = Result {
                try engine.applyCSVColumnMutation(
                    mutation,
                    snapshot: snapshot,
                    index: index,
                    delimiter: index.delimiter,
                    cancellation: { token.isCancelled },
                    progress: reportProgress
                )
            }

            DispatchQueue.main.async { [weak self] in
                guard let self, self.bulkCancellation === token else { return }
                self.bulkCancellation = nil
                self.isBulkEditing = false
                switch result {
                case let .success(summary):
                    if summary.didChange {
                        self.checkpointRecovery()
                        self.finishSuccessfulCSVMutation(
                            status: "Updated \(summary.changedRecordCount.formatted()) CSV rows"
                        )
                    } else {
                        self.callbacks.documentChanged?(self.engine.byteCount, self.isEdited)
                        self.callbacks.statusChanged?("No CSV values changed", false, false)
                    }
                    completion(.success(summary))
                case .failure(let error):
                    if error is CancellationError
                        || (error as? CSVRowIndex.IndexError) == .cancelled {
                        self.finishCancelledCSVMutation(status: "CSV column update cancelled")
                        completion(.failure(CancellationError()))
                    } else {
                        self.finishFailedCSVMutation(error)
                        completion(.failure(error))
                    }
                }
            }
        }
    }

    func editorCancelCSVMutation() {
        cancelBulkOperation()
    }

    /// Freezes every user mutation while AppKit reviews whether the current
    /// document may be replaced. A slow asynchronous save snapshots one root;
    /// allowing a newer edit before `canClose` completes would let AppKit
    /// approve navigation and discard that newer root.
    @discardableResult
    func beginDocumentNavigationReview() -> Bool {
        guard !isMutationSuspended, !isBulkEditing else { return false }
        isMutationSuspended = true
        return true
    }

    func endDocumentNavigationReview() {
        isMutationSuspended = false
    }

    func editorDidCommitEdit(replaced range: Range<Int64>, insertedByteCount: Int64) {
        invalidateSearchResults()
        lineLookupCancellation?.cancel()
        rebuildLineIndexAfterEdit(unchangedPrefixByteCount: range.lowerBound)
        callbacks.documentChanged?(engine.byteCount, isEdited)
        callbacks.statusChanged?("Edited", false, false)
    }

    func editorLineLocation(at byteOffset: Int64) -> EditorLineLocation {
        let clamped = min(max(0, byteOffset), engine.byteCount)
        let progress = lineIndex.progress
        if lineLookupCancellation == nil,
           clamped <= progress.indexedByteCount,
           let exact = try? lineIndex.lineAndColumn(forByteOffset: clamped) {
            return EditorLineLocation(
                lineNumber: exact.line + 1,
                lineStartByteOffset: clamped - exact.column
            )
        }

        // A random jump must never wait for a scan from byte zero. Find the
        // local line start with one small backward read and estimate only the
        // line label until the sparse index catches up.
        let lookback: Int64 = 64 << 10
        let lower = max(0, clamped - lookback)
        var lineStart = lower
        if let data = try? engine.snapshot().data(in: lower..<clamped), !data.isEmpty {
            if let newline = data.lastIndex(of: 0x0A) {
                lineStart = lower + Int64(newline + 1)
            } else if let carriageReturn = data.lastIndex(of: 0x0D) {
                lineStart = lower + Int64(carriageReturn + 1)
            }
        }
        let estimate = Int64(Double(clamped) / max(1, estimatedBytesPerLine)) + 1
        return EditorLineLocation(lineNumber: max(1, estimate), lineStartByteOffset: lineStart)
    }

    func editorSelectionDidChange(byteRange: Range<Int64>, line: Int64, column: Int) {
        lastSelection = byteRange
        callbacks.selectionChanged?(byteRange, line, column)
    }

    func editorDidLoadViewport(byteRange: Range<Int64>) {
        callbacks.editorViewportChanged?(byteRange, engine.byteCount)
    }

    func editorDidExpose(byteRange: Range<Int64>) {
        // Deliberately no caching here: the viewport already owns the sole
        // decoded copy and file-backed read buffers remain bounded.
        callbacks.searchRangeExposed?(byteRange)
    }

    func editorDidDiscoverStructure(
        folds: [SyntaxFoldRange],
        viewportData: Data,
        viewportBaseOffset: Int64
    ) {
        callbacks.structureChanged?(folds, viewportData, viewportBaseOffset, syntaxFileType)
    }

    func editorDidFail(_ error: Error) {
        callbacks.error?(error)
    }

    func configureSearch(
        query: String,
        regularExpression: Bool,
        caseSensitive: Bool,
        wholeWords: Bool
    ) {
        let normalizedWholeWords = regularExpression ? false : wholeWords
        if query != searchQuery
            || regularExpression != searchUsesRegularExpression
            || caseSensitive != searchIsCaseSensitive
            || normalizedWholeWords != searchMatchesWholeWords {
            searchController.cancel()
            currentMatch = nil
            callbacks.matchChanged?(nil)
            callbacks.searchResultsInvalidated?()
        }
        searchQuery = query
        searchUsesRegularExpression = regularExpression
        searchIsCaseSensitive = caseSensitive
        searchMatchesWholeWords = normalizedWholeWords

        guard !query.isEmpty else {
            callbacks.statusChanged?("Ready", false, false)
            return
        }
        if regularExpression {
            do {
                _ = try NSRegularExpression(pattern: query)
                callbacks.statusChanged?("Regex ready", false, false)
            } catch {
                callbacks.statusChanged?("Invalid regular expression", false, true)
            }
        }
    }

    /// Activates a retained Find All result without launching another scan.
    /// The full SearchMatch is kept so regex capture groups remain available
    /// to Replace Current when a result row is selected.
    func focusSearchMatch(_ match: SearchMatch?) {
        currentMatch = match
        if let match { lastSelection = match.byteRange }
    }

    func cancelSearchOperation() {
        searchController.cancel()
    }

    func findNext(backwards: Bool, from selection: Range<Int64>? = nil) {
        guard !searchQuery.isEmpty else { return }
        let selection = selection ?? lastSelection
        let origin = backwards ? selection.lowerBound : selection.upperBound
        let continuingEmptyMatch = searchUsesRegularExpression
            && currentMatch?.byteRange == origin..<origin
        let wrap = LighTxtSettings.shared.search.wrapAround
        callbacks.statusChanged?("Searching…", true, false)
        searchController.findOne(
            query: searchQuery,
            regularExpression: searchUsesRegularExpression,
            from: origin,
            backwards: backwards,
            skippingEmptyMatchAtOrigin: continuingEmptyMatch,
            wrapAround: wrap,
            options: currentSearchOptions
        ) { [weak self] result in
            guard let self else { return }
            switch result {
            case let .success(match):
                self.currentMatch = match
                self.callbacks.matchChanged?(match)
                if let match {
                    self.callbacks.statusChanged?(
                        "Match at byte \(match.byteRange.lowerBound.formatted())",
                        false,
                        false
                    )
                } else {
                    let end = backwards ? "No earlier matches" : "No later matches"
                    self.callbacks.statusChanged?(wrap ? "No matches" : end, false, false)
                }
            case let .failure(error):
                self.currentMatch = nil
                self.callbacks.matchChanged?(nil)
                self.callbacks.statusChanged?(error.localizedDescription, false, true)
            }
        }
    }

    func findAll(
        retainedLimit: Int = 20_000,
        scanMatchLimit: Int? = nil
    ) {
        guard !searchQuery.isEmpty else { return }
        callbacks.statusChanged?(
            scanMatchLimit == nil ? "Searching entire file…" : "Finding the first matches…",
            true,
            false
        )
        searchController.findAll(
            query: searchQuery,
            regularExpression: searchUsesRegularExpression,
            options: currentSearchOptions,
            retainedLimit: retainedLimit,
            scanMatchLimit: scanMatchLimit,
            progress: { [weak self] update in
                self?.callbacks.statusChanged?(
                    "Searching \(Int(update.fractionCompleted * 100))%  ·  \(update.matchesFound.formatted()) \(update.matchesFound == 1 ? "match" : "matches")",
                    true,
                    false
                )
            },
            completion: { [weak self] result in
                guard let self else { return }
                switch result {
                case let .success(summary):
                    self.callbacks.findAllCompleted?(summary)
                    if summary.isComplete {
                        let suffix = summary.retainedLimitReached ? " (first results retained)" : ""
                        self.callbacks.statusChanged?(
                            "\(summary.totalMatches.formatted()) \(summary.totalMatches == 1 ? "match" : "matches") in \(summary.elapsed.formatted(.number.precision(.fractionLength(2)))) s\(suffix)",
                            false,
                            false
                        )
                    } else {
                        self.callbacks.statusChanged?(
                            "Showing first \(summary.totalMatches.formatted()) matches  ·  Find All to count",
                            false,
                            false
                        )
                    }
                case .failure(let error as CancellationError):
                    _ = error
                    self.callbacks.statusChanged?("Search cancelled", false, false)
                case .failure(let error):
                    self.callbacks.statusChanged?(error.localizedDescription, false, true)
                }
            }
        )
    }

    func replaceCurrent(with template: String) throws -> SearchMatch? {
        guard !isReadOnly else { throw readOnlyError }
        guard !isMutationSuspended else {
            throw LighTxtSessionError.documentNavigationInProgress
        }
        guard !isBulkEditing else {
            throw LighTxtSessionError.bulkOperationInProgress
        }
        guard let match = currentMatch else { return nil }
        searchController.cancel()
        callbacks.searchResultsInvalidated?()
        let snapshot = try engine.snapshot()
        let replacement: Data
        if searchUsesRegularExpression {
            replacement = try match.expandingUTF8ReplacementTemplate(template, in: snapshot)
        } else {
            replacement = Data(template.utf8)
        }
        try engine.replace(byteRange: match.byteRange, with: replacement)
        recordRecoveryTransaction(
            Self.makeRecoveryTransaction(
                edits: [ByteEdit(byteRange: match.byteRange, replacement: replacement)],
                snapshot: snapshot
            )
        )
        let replacementRange = match.byteRange.lowerBound..<(match.byteRange.lowerBound + Int64(replacement.count))
        currentMatch = SearchMatch(byteRange: replacementRange)
        rebuildLineIndexAfterEdit(unchangedPrefixByteCount: match.byteRange.lowerBound)
        callbacks.documentChanged?(engine.byteCount, isEdited)
        callbacks.matchChanged?(currentMatch)
        return currentMatch
    }

    func replaceAll(
        with replacement: String,
        completion: @escaping (Result<Int, Error>) -> Void
    ) {
        guard !isReadOnly else {
            completion(.failure(readOnlyError))
            return
        }
        guard !isMutationSuspended else {
            completion(.failure(LighTxtSessionError.documentNavigationInProgress))
            return
        }
        guard !isBulkEditing else {
            completion(.failure(LighTxtSessionError.bulkOperationInProgress))
            return
        }
        guard !searchQuery.isEmpty else {
            completion(.failure(LighTxtCoreError.emptySearchPattern))
            return
        }
        searchController.cancel()
        currentMatch = nil
        callbacks.matchChanged?(nil)
        callbacks.searchResultsInvalidated?()
        bulkCancellation?.cancel()
        let token = CancellationToken()
        bulkCancellation = token
        isBulkEditing = true
        let engine = self.engine
        let pattern: SearchPattern = searchUsesRegularExpression
            ? .regularExpression(searchQuery)
            : .literal(searchQuery)
        let regex = searchUsesRegularExpression
        let searchOptions = currentSearchOptions
        callbacks.statusChanged?("Replacing…", true, false)
        callbacks.documentChanged?(engine.byteCount, true)

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result: Result<BulkReplaceResult, Error>
            var lastProgressUpdate = CFAbsoluteTimeGetCurrent() - 1
            let reportProgress: (BulkReplaceProgress) -> Void = { update in
                let now = CFAbsoluteTimeGetCurrent()
                guard now - lastProgressUpdate >= 0.10 || update.fractionCompleted >= 1 else { return }
                lastProgressUpdate = now
                DispatchQueue.main.async { [weak self] in
                    guard self?.bulkCancellation === token else { return }
                    self?.callbacks.statusChanged?(
                        "Replacing \(Int(update.fractionCompleted * 100))%  ·  \(update.replacementCount.formatted())",
                        true,
                        false
                    )
                }
            }
            do {
                let replacementResult: BulkReplaceResult
                if regex {
                    replacementResult = try engine.replaceAll(
                        matching: pattern,
                        withUTF8Template: replacement,
                        options: searchOptions,
                        cancellation: token,
                        progress: reportProgress
                    )
                } else {
                    replacementResult = try engine.replaceAll(
                        matching: pattern,
                        with: Data(replacement.utf8),
                        options: searchOptions,
                        cancellation: token,
                        progress: reportProgress
                    )
                }
                result = .success(replacementResult)
            } catch {
                result = .failure(error)
            }

            DispatchQueue.main.async { [weak self] in
                guard let self, self.bulkCancellation === token else { return }
                self.bulkCancellation = nil
                self.isBulkEditing = false
                switch result {
                case let .success(summary):
                    if summary.replacementCount > 0 {
                        self.checkpointRecovery()
                    }
                    self.currentMatch = nil
                    self.rebuildLineIndexAfterEdit()
                    self.callbacks.documentChanged?(self.engine.byteCount, self.isEdited)
                    self.callbacks.matchChanged?(nil)
                    self.callbacks.statusChanged?(
                        "Replaced \(summary.replacementCount.formatted()) \(summary.replacementCount == 1 ? "match" : "matches")",
                        false,
                        false
                    )
                    completion(.success(summary.replacementCount))
                case .failure(let error as CancellationError):
                    _ = error
                    self.callbacks.documentChanged?(self.engine.byteCount, self.isEdited)
                    self.callbacks.statusChanged?("Replace All cancelled", false, false)
                    completion(.failure(CancellationError()))
                case .failure(let error):
                    self.callbacks.documentChanged?(self.engine.byteCount, self.isEdited)
                    self.callbacks.statusChanged?(error.localizedDescription, false, true)
                    completion(.failure(error))
                }
            }
        }
    }

    func cancelBulkOperation() {
        bulkCancellation?.cancel()
    }

    private var currentSearchOptions: SearchOptions {
        SearchOptions(
            caseSensitive: searchIsCaseSensitive,
            matchesWholeWords: searchMatchesWholeWords
        )
    }

    @discardableResult
    func undo() -> Bool {
        guard !isReadOnly, !isMutationSuspended, !isBulkEditing else { return false }
        guard engine.undo() else { return false }
        if !recoveryPausedUntilSave {
            if let transaction = recoveryUndoTransactions.popLast(), let inverse = transaction.inverse {
                recoveryCoordinator?.record(inverse, resultingByteCount: engine.byteCount)
                recoveryRedoTransactions.append(transaction)
            } else {
                checkpointRecovery()
            }
        }
        invalidateSearchResults()
        lineLookupCancellation?.cancel()
        rebuildLineIndexAfterEdit()
        callbacks.documentChanged?(engine.byteCount, isEdited)
        callbacks.statusChanged?("Undid edit", false, false)
        return true
    }

    @discardableResult
    func redo() -> Bool {
        guard !isReadOnly, !isMutationSuspended, !isBulkEditing else { return false }
        guard engine.redo() else { return false }
        if !recoveryPausedUntilSave {
            if let transaction = recoveryRedoTransactions.popLast() {
                recoveryCoordinator?.record(transaction.forward, resultingByteCount: engine.byteCount)
                recoveryUndoTransactions.append(transaction)
            } else {
                checkpointRecovery()
            }
        }
        invalidateSearchResults()
        lineLookupCancellation?.cancel()
        rebuildLineIndexAfterEdit()
        callbacks.documentChanged?(engine.byteCount, isEdited)
        callbacks.statusChanged?("Redid edit", false, false)
        return true
    }

    func byteOffset(forOneBasedLine line: Int64, completion: @escaping (Result<Int64?, Error>) -> Void) {
        let requested = max(0, line - 1)
        let index = lineIndex
        lineLookupCancellation?.cancel()
        let token = CancellationToken()
        lineLookupCancellation = token
        callbacks.statusChanged?("Locating line \(line.formatted())…", true, false)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result {
                try index.byteOffset(forLine: requested, cancellation: { token.isCancelled })
            }
            DispatchQueue.main.async {
                guard let self, self.lineLookupCancellation === token else { return }
                self.lineLookupCancellation = nil
                self.callbacks.statusChanged?("Ready", false, false)
                guard !token.isCancelled else { return }
                completion(result)
            }
        }
    }

    func adoptSavedURL(_ url: URL) {
        // A successful Save As can rebase the engine onto a replacement inode.
        // Refresh the reader closure immediately so the sparse index does not
        // keep the old mapping (and its potentially enormous unlinked inode)
        // alive until the next edit.
        rebuildLineIndexAfterEdit()
        if let scratchBackingURL {
            try? FileManager.default.removeItem(at: scratchBackingURL)
            self.scratchBackingURL = nil
        }
        sourceURL = url
        originalSourceURL = url
        isScratchDocument = false
        requiresDestinationSave = false
        infersUntitledSaveFormat = false
        transcodedScratchFile = nil
        sourceTextEncoding = .utf8
        textEncoding = .utf8
        let detectedType = SyntaxFileTypeDetector.knownType(
            forPathExtension: url.pathExtension
        )
        // Save As writes the current byte stream; it never encodes a Parquet
        // container. A text document named with a .parquet suffix must not
        // become a binary, read-only table after the save completes.
        if let detectedType, detectedType != .parquet {
            syntaxFileType = detectedType
        }
        switch url.pathExtension.lowercased() {
        case "tsv": delimitedTextDelimiter = .tab
        case "psv": delimitedTextDelimiter = .pipe
        default: break
        }
        reopenOptions = DocumentOpenOptions(
            format: Self.openAsFormat(
                for: syntaxFileType,
                delimiter: delimitedTextDelimiter
            ),
            encoding: .fileBackedUTF8
        )
        callbacks.documentChanged?(engine.byteCount, isEdited)
        resetRecoveryAfterSave(baseURL: url)
    }

    /// Refreshes snapshot-backed readers after an ordinary save without
    /// adopting any URL supplied by the caller.
    func didSaveInPlace() {
        rebuildLineIndexAfterEdit()
        callbacks.documentChanged?(engine.byteCount, isEdited)
        resetRecoveryAfterSave(baseURL: engine.documentURL)
    }

    func markAsScratchBacking() {
        isUserReadOnly = false
        isScratchDocument = true
        scratchBackingURL = sourceURL
        requiresDestinationSave = true
        infersUntitledSaveFormat = false
        sourceTextEncoding = .utf8
        textEncoding = .utf8
        reopenOptions = DocumentOpenOptions(
            format: Self.openAsFormat(
                for: syntaxFileType,
                delimiter: delimitedTextDelimiter
            ),
            encoding: .explicit(.utf8)
        )
        recoveryCoordinator?.discardAfterSuccessfulSave()
        recoveryCoordinator = nil
        recoveryPausedUntilSave = false
        configureRecoveryCoordinator(isUntitled: true)
    }

    func prepareForClose() {
        // A normal NSDocument close follows Save/Discard review. Recovery is
        // only for abnormal termination, so an explicit close removes it.
        recoveryCoordinator?.discardAfterSuccessfulSave()
        searchController.cancel()
        bulkCancellation?.cancel()
        bulkCancellation = nil
        isBulkEditing = false
        lineIndexWarmupWork?.cancel()
        lineIndexCancellation.cancel()
        lineLookupCancellation?.cancel()
        sourceEncodingValidationCancellation?.cancel()
        sourceEncodingValidationCancellation = nil
        engine.close()
    }

    func updateRecoveryMetadata(_ metadata: RecoveryMetadata) {
        recoveryCoordinator?.updateMetadata(metadata, byteCount: engine.byteCount)
    }

    /// Recovery UI state is a one-shot input for the first window created for
    /// the recovered session. Consuming it prevents a later replacement
    /// window from unexpectedly jumping back to the crash-time state.
    func takeRestoredRecoveryMetadata() -> RecoveryMetadata? {
        defer { restoredRecoveryMetadata = nil }
        return restoredRecoveryMetadata
    }

    private nonisolated static func makeRecoveryTransaction(
        edits: [ByteEdit],
        snapshot: DocumentSnapshot
    ) -> RecoveryTransaction? {
        guard edits.count <= RecoveryTransaction.maximumHistoryReferences else { return nil }
        let journalBatchBudget = RecoveryJournalConfiguration.default.maximumInsertedBytesPerOperation
        var forwardBytes = 0
        for edit in edits {
            guard edit.replacement.count <= journalBatchBudget - forwardBytes,
                  edit.byteRange.lowerBound >= 0, edit.byteRange.upperBound <= snapshot.byteCount else { return nil }
            forwardBytes += edit.replacement.count
        }
        let ordered = edits.enumerated().filter {
            !$0.element.byteRange.isEmpty || !$0.element.replacement.isEmpty
        }.sorted { lhs, rhs in
            if lhs.element.byteRange.lowerBound != rhs.element.byteRange.lowerBound {
                return lhs.element.byteRange.lowerBound > rhs.element.byteRange.lowerBound
            }
            if lhs.element.byteRange.upperBound != rhs.element.byteRange.upperBound {
                return lhs.element.byteRange.upperBound > rhs.element.byteRange.upperBound
            }
            return lhs.offset > rhs.offset
        }.map(\.element)
        // A small Data slice can retain its caller's much larger allocation.
        // Own exactly the bytes charged to the journal and its history.
        let forward = ordered.map { edit in
            RecoveryPendingEdit(byteRange: edit.byteRange, replacement: edit.replacement.withUnsafeBytes { Data($0) })
        }
        let forwardOnly = RecoveryTransaction(forward: forward, inverse: nil, payloadBytes: forwardBytes)
        guard forwardBytes <= RecoveryTransaction.maximumHistoryBytes,
              ordered.count <= RecoveryTransaction.maximumHistoryReferences / 2 else { return forwardOnly }

        // Check the full transaction before reading the first inverse byte.
        var payloadBytes = forwardBytes
        for edit in ordered {
            guard edit.byteRange.count <= 1 << 20,
                  edit.byteRange.count <= RecoveryTransaction.maximumHistoryBytes - payloadBytes else { return forwardOnly }
            payloadBytes += edit.byteRange.count
        }
        var inverse: [RecoveryPendingEdit] = []
        inverse.reserveCapacity(ordered.count)
        for edit in ordered.reversed() {
            guard let previous = try? snapshot.data(in: edit.byteRange) else { return forwardOnly }
            let insertedUpper = edit.byteRange.lowerBound + Int64(edit.replacement.count)
            inverse.append(RecoveryPendingEdit(
                byteRange: edit.byteRange.lowerBound..<insertedUpper,
                replacement: previous
            ))
        }
        return RecoveryTransaction(forward: forward, inverse: inverse, payloadBytes: payloadBytes)
    }

    private func recordRecoveryTransaction(_ build: @autoclosure () -> RecoveryTransaction?) {
        guard !recoveryPausedUntilSave else { return }
        guard let transaction = build() else {
            checkpointRecovery()
            return
        }
        // A no-op consumes no piece-table history and must keep both stacks aligned.
        guard !transaction.forward.isEmpty else { return }
        recoveryCoordinator?.record(transaction.forward, resultingByteCount: engine.byteCount)
        recoveryRedoTransactions.removeAll(keepingCapacity: true)
        guard transaction.inverse != nil else {
            // The forward delta still journals the edit. A later Undo past
            // this point uses a checkpoint of the restored piece-table root.
            recoveryUndoTransactions.removeAll(keepingCapacity: false)
            return
        }
        recoveryUndoTransactions.append(transaction)
        var remainingBytes = RecoveryTransaction.maximumHistoryBytes
        var remainingReferences = RecoveryTransaction.maximumHistoryReferences
        var keep = 0
        for recent in recoveryUndoTransactions.reversed().prefix(RecoveryTransaction.maximumHistoryTransactions) {
            guard recent.payloadBytes <= remainingBytes, recent.referenceCount <= remainingReferences else { break }
            remainingBytes -= recent.payloadBytes
            remainingReferences -= recent.referenceCount
            keep += 1
        }
        recoveryUndoTransactions.removeFirst(recoveryUndoTransactions.count - keep)
        // Undo and Redo only move existing records between the two stacks.
    }

#if LIGHTXT_STANDALONE_CSV_SESSION_QA
    func qaFlushRecovery() { recoveryCoordinator?.flushSynchronously() }

    var qaRecoveryHistoryUsage: (bytes: Int, references: Int, transactions: Int) {
        let transactions = recoveryUndoTransactions + recoveryRedoTransactions
        return (transactions.reduce(0) { $0 + $1.payloadBytes },
                transactions.reduce(0) { $0 + $1.referenceCount }, transactions.count)
    }
#endif

    private func checkpointRecovery(rebasingOn baseURL: URL? = nil) {
        recoveryUndoTransactions.removeAll(keepingCapacity: false)
        recoveryRedoTransactions.removeAll(keepingCapacity: false)
        if recoveryCoordinator == nil {
            configureRecoveryCoordinator(isUntitled: requiresDestinationSave || sourceURL == nil)
        }
        do {
            let snapshot = try engine.snapshot()
            recoveryPausedUntilSave = false
            recoveryCoordinator?.checkpoint(snapshot, rebasingOn: baseURL, fingerprint: engine.recoveryBaseFingerprint)
        } catch {
            handleRecoveryFailure(error)
        }
    }

    private func configureRecoveryCoordinator(isUntitled: Bool) {
        guard !isReadOnly, recoveryCoordinator == nil else { return }
        let coordinator = try? DocumentRecoveryCoordinator(
            baseURL: engine.documentURL,
            displayName: originalSourceURL?.lastPathComponent,
            fileType: syntaxFileType.rawValue,
            isUntitled: isUntitled,
            expectedBaseFingerprint: engine.recoveryBaseFingerprint
        )
        coordinator?.onFailure = { [weak self] error in
            self?.handleRecoveryFailure(error)
        }
        recoveryCoordinator = coordinator
    }

    private func startSourceEncodingValidation(
        snapshots: [DocumentSnapshot]
    ) {
        sourceEncodingValidationCancellation?.cancel()
        let token = CancellationToken()
        sourceEncodingValidationCancellation = token

        DispatchQueue.global(qos: .utility).async { [weak self] in
            let result: Result<Void, Error> = Result {
                for snapshot in snapshots {
                    try StreamingUnicodeTranscoder.validateUTF8(
                        snapshot: snapshot,
                        cancellation: token
                    )
                }
            }
            DispatchQueue.main.async { [weak self] in
                guard let self,
                      self.sourceEncodingValidationCancellation === token else { return }
                self.sourceEncodingValidationCancellation = nil
                guard !token.isCancelled else { return }
                self.isSourceEncodingValidationPending = false

                switch result {
                case .success:
                    self.configureRecoveryCoordinator(
                        isUntitled: self.requiresDestinationSave
                    )
                    self.callbacks.accessStateChanged?()
                    self.callbacks.statusChanged?("UTF-8 encoding verified", false, false)
                case .failure(let error):
                    self.hasUnresolvedSourceEncoding = true
                    self.callbacks.accessStateChanged?()
                    self.callbacks.statusChanged?(
                        self.readOnlyNotice ?? error.localizedDescription,
                        false,
                        true
                    )
                }
            }
        }
    }

    private func handleRecoveryFailure(_ error: Error) {
        recoveryPausedUntilSave = true
        recoveryUndoTransactions.removeAll(keepingCapacity: false)
        recoveryRedoTransactions.removeAll(keepingCapacity: false)
        callbacks.statusChanged?(
            "Crash recovery paused: \(error.localizedDescription)",
            false,
            true
        )
    }

    private func resetRecoveryAfterSave(baseURL: URL?) {
        if engine.hasUnsavedChanges {
            checkpointRecovery(rebasingOn: baseURL)
            return
        }
        recoveryCoordinator?.discardAfterSuccessfulSave()
        recoveryCoordinator = nil
        recoveryUndoTransactions.removeAll(keepingCapacity: false)
        recoveryRedoTransactions.removeAll(keepingCapacity: false)
        recoveryPausedUntilSave = false
        configureRecoveryCoordinator(isUntitled: baseURL == nil)
    }

    private static func openAsFormat(
        for syntaxFileType: SyntaxFileType,
        delimiter: DelimitedTextDelimiter
    ) -> DocumentOpenAsFormat {
        switch syntaxFileType {
        case .plainText: .plainText
        case .json: .json
        case .jsonLines: .jsonLines
        case .markdown: .markdown
        case .sql: .sql
        case .xml: .xml
        case .csv: .delimitedText(delimiter)
        case .yaml: .yaml
        // Parquet is selected through its extension/magic bytes, not the text
        // Open As model. Automatic preserves that binary detection on reload.
        case .parquet: .automatic
        }
    }

    private func beginCSVMutation(status: String) throws -> CancellationToken {
        guard !isReadOnly else { throw readOnlyError }
        guard syntaxFileType == .csv else {
            throw LighTxtSessionError.csvMutationUnavailable
        }
        guard !isMutationSuspended else {
            throw LighTxtSessionError.documentNavigationInProgress
        }
        guard !isBulkEditing else {
            throw LighTxtSessionError.bulkOperationInProgress
        }
        invalidateSearchResults()
        let token = CancellationToken()
        bulkCancellation = token
        isBulkEditing = true
        callbacks.statusChanged?(status, true, false)
        // The in-flight flag participates in `isEdited`, ensuring Close/Quit
        // invokes AppKit's save review while the old root is still visible.
        callbacks.documentChanged?(engine.byteCount, true)
        return token
    }

    private func finishSuccessfulCSVMutation(status: String) {
        lineLookupCancellation?.cancel()
        rebuildLineIndexAfterEdit()
        callbacks.documentChanged?(engine.byteCount, isEdited)
        callbacks.statusChanged?(status, false, false)
    }

    private func finishCancelledCSVMutation(status: String) {
        callbacks.documentChanged?(engine.byteCount, isEdited)
        callbacks.statusChanged?(status, false, false)
    }

    private func finishFailedCSVMutation(_ error: Error) {
        callbacks.documentChanged?(engine.byteCount, isEdited)
        callbacks.statusChanged?(error.localizedDescription, false, true)
    }

    private func invalidateSearchResults() {
        searchController.cancel()
        currentMatch = nil
        callbacks.matchChanged?(nil)
        callbacks.searchResultsInvalidated?()
    }

    private func rebuildLineIndexAfterEdit(unchangedPrefixByteCount: Int64 = 0) {
        // Every root change invalidates an in-flight exact Go to Line scan.
        // Cancel it before taking the index's invalidation lock so a main-
        // thread edit never waits behind a multi-gigabyte lookup.
        lineLookupCancellation?.cancel()
        lineLookupCancellation = nil
        let prior = lineIndex.progress
        if prior.indexedByteCount > 0 {
            estimatedBytesPerLine = max(
                1,
                Double(prior.indexedByteCount) / Double(max(1, prior.knownLineCount))
            )
        }
        lineIndexCancellation.cancel()
        lineIndexCancellation = CancellationToken()
        lineIndexResidentStateWasPurged = false
        do {
            let snapshot = try engine.snapshot()
            _ = try lineIndex.invalidate(
                byteCount: snapshot.byteCount,
                sourceRevision: snapshot.revision,
                unchangedPrefixByteCount: unchangedPrefixByteCount,
                reader: { range in try snapshot.data(in: range) }
            )
            // Re-index a small prefix only after typing settles. Go to Line
            // extends the sparse index on demand; beginning a 1 MiB scan in
            // every key-event path would turn an otherwise logarithmic edit
            // into avoidable file I/O.
            lineIndexWarmupWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                self?.startBackgroundLineScan(maximumWarmupChunks: 1)
            }
            lineIndexWarmupWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
        } catch {
            callbacks.error?(error)
        }
    }

    private func startBackgroundLineScan(maximumWarmupChunks: Int) {
        lineIndexWarmupWork = nil
        let index = lineIndex
        let token = lineIndexCancellation
        let generation = index.generation
        DispatchQueue.global(qos: .utility).async { [weak self] in
            do {
                // Warm only a small prefix. Eagerly walking a 24 GiB document
                // merely to learn its total line count would turn opening into
                // an unsolicited full-disk scan. Exact Go to Line queries extend
                // this same sparse index on demand, still in bounded chunks.
                var lastResult: SparseUTF8LineIndex.ScanResult?
                for _ in 0..<maximumWarmupChunks {
                    let result = try index.scanNextChunk(
                        generation: generation,
                        cancellation: { token.isCancelled }
                    )
                    lastResult = result
                    let progress = result.progress
                    if progress.indexedByteCount > 0 {
                        let average = Double(progress.indexedByteCount) / Double(max(1, progress.knownLineCount))
                        DispatchQueue.main.async { [weak self] in
                            self?.estimatedBytesPerLine = max(1, average)
                        }
                    }
                    guard result.stopReason == .advanced else { break }
                }
                guard let result = lastResult, result.stopReason == .completed else { return }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.lineIndex.generation == generation else { return }
                    let lines = result.progress.totalLineCount ?? result.progress.knownLineCount
                    self.callbacks.statusChanged?("Indexed \(lines.formatted()) lines", false, false)
                }
            } catch {
                guard !token.isCancelled else { return }
                DispatchQueue.main.async { [weak self] in self?.callbacks.error?(error) }
            }
        }
    }

}

enum LighTxtSessionError: Error, LocalizedError {
    case bulkOperationInProgress
    case saveInProgress
    case documentNavigationInProgress
    case csvMutationUnavailable
    case readOnlyDocument
    case editingLocked
    case textEncodingValidationInProgress
    case unresolvedTextEncoding
    case parquetExportUnsupported

    var errorDescription: String? {
        switch self {
        case .bulkOperationInProgress:
            "Finish or cancel the current document operation before editing."
        case .saveInProgress:
            "A save is already in progress."
        case .documentNavigationInProgress:
            "Finish switching documents before editing."
        case .csvMutationUnavailable:
            "CSV row and column operations are available only for CSV documents."
        case .readOnlyDocument:
            "Parquet documents are read-only."
        case .editingLocked:
            "To edit this file, turn off Read-Only in the File menu."
        case .textEncodingValidationInProgress:
            "LighTxt is checking the complete file’s UTF-8 encoding before enabling changes."
        case .unresolvedTextEncoding:
            "This file’s text encoding couldn’t be identified. It is read-only so the original bytes cannot be damaged. Reopen it with File > Open As… and choose an encoding."
        case .parquetExportUnsupported:
            "LighTxt can view Parquet files, but it does not export text as Parquet."
        }
    }
}

extension SyntaxFileType {
    var displayName: String {
        switch self {
        case .plainText: "Plain Text"
        case .json: "JSON"
        case .jsonLines: "JSON Lines"
        case .markdown: "Markdown"
        case .sql: "SQL"
        case .xml: "XML"
        case .csv: "CSV"
        case .yaml: "YAML"
        case .parquet: "Parquet"
        }
    }

    var displayAbbreviation: String {
        switch self {
        case .plainText: "TXT"
        case .markdown: "MD"
        case .parquet: "PARQUET"
        default: rawValue.uppercased()
        }
    }
}
