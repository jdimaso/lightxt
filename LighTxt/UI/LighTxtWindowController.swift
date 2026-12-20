import AppKit
import QuartzCore
import UniformTypeIdentifiers

private nonisolated struct JSONSidebarPreviewBatch: Sendable {
    let page: JSONStructureChildrenPage
    let previews: [JSONStructureNodePreview?]
}

private nonisolated enum JSONSidebarPathComponent: Sendable {
    case member(JSONStructureNode)
    case index(Int64)
    case unavailable
}

fileprivate enum OpeningPresentation {
    case source, view, prettified, end, follow

    @MainActor
    init(document: LighTxtDocument, preferences: FilePreferences) {
        let session = document.session
        if let recovery = session.restoredRecoveryMetadata {
            let mode = recovery.window?.presentationMode.flatMap(Int.init)
            self = mode == DocumentPresentationMode.view.rawValue || session.syntaxFileType == .parquet
                ? .view : .source
            return
        }
        // A log may be recognized as delimited text or JSON. Honor explicit
        // Open As choices and never try to show Parquet as editable text.
        if session.syntaxFileType != .parquet,
           document.fileURL?.pathExtension.lowercased() == "log",
           session.reopenOptions.format == .automatic || session.syntaxFileType == .plainText,
           preferences.logs != .beginning {
            self = preferences.logs == .follow ? .follow : .end
            return
        }
        switch session.syntaxFileType {
        case .json:
            switch preferences.json {
            case .source: self = .source
            case .tree: self = .view
            case .prettified: self = .prettified
            }
        case .jsonLines: self = preferences.jsonLines == .records ? .view : .source
        case .markdown: self = preferences.markdown == .preview ? .view : .source
        case .yaml: self = preferences.yaml == .prettified ? .prettified : .source
        case .csv: self = preferences.csv == .table ? .view : .source
        case .parquet: self = .view
        case .plainText, .xml, .sql: self = .source
        }
    }
}

private nonisolated enum JSONSidebarCopyRequest: Sendable, Equatable {
    case value
    case object
    case path

    var subject: String {
        switch self {
        case .value: return "value"
        case .object: return "object"
        case .path: return "JSON path"
        }
    }
}

private nonisolated struct JSONSidebarPasteboardPayload: Sendable {
    let text: String
    let wasTruncated: Bool
}

@MainActor
final class LighTxtWindowController: NSWindowController, NSWindowDelegate {
    private static let automaticReloadDefaultsKey = "LighTxt.AutomaticallyReloadCleanFiles"
    private var editorViewController: LighTxtEditorViewController
    private let preferredInitialContentSize: NSSize
    private var needsInitialExpandedFrame: Bool
    private var pendingNavigation: (
        url: URL,
        openOptions: DocumentOpenOptions,
        completion: ((LighTxtDocument?, Error?) -> Void)?
    )?
    private var isReloadingFromDisk = false
    private var externalFileMonitor: ExternalFileMonitor?
    private var externalChangeDecisions = ExternalFileChangeDecisionTracker()
    private var latestExternalFileChange: ExternalFileChange?
    private var isExportingLocalEdits = false
    private var externalSaveObserver: NSObjectProtocol?
    private var followsEndOfFile = false
    private var pendingRestoredMetadata: RecoveryMetadata?
    private var inactiveResidentPurgeWorkItem: DispatchWorkItem?
#if LIGHTXT_RUNTIME_QA
    private var runtimeQAInactivePurgeMinimumByteCount: Int64?
    private var runtimeQAInactivePurgeDelay: TimeInterval?
    private(set) var runtimeQAInactivePurgeAttemptCount = 0
    private(set) var runtimeQAInactivePurgeAcceptedCount = 0
    private(set) var runtimeQAResidentReactivationCount = 0
    private(set) var runtimeQAExternalChangePresentationCount = 0
#endif

    var automaticallyReloadsCleanFiles: Bool {
        get {
            let defaults = UserDefaults.standard
            if defaults.object(forKey: Self.automaticReloadDefaultsKey) == nil { return true }
            return defaults.bool(forKey: Self.automaticReloadDefaultsKey)
        }
        set { UserDefaults.standard.set(newValue, forKey: Self.automaticReloadDefaultsKey) }
    }

    var isFollowingEndOfFile: Bool { followsEndOfFile }
    var canExportCurrentView: Bool { editorViewController.canExportCurrentView }
    var isExportingCurrentView: Bool { editorViewController.isExportingCurrentView }
    var canExportCurrentDocumentAsPDF: Bool {
        editorViewController.canExportCurrentDocumentAsPDF
    }
    var canPrintCurrentDocument: Bool { editorViewController.canPrintCurrentDocument }

    init(document: LighTxtDocument) {
        let initialSize = Self.initialContentSize()
        let editor = LighTxtEditorViewController(document: document)
        editorViewController = editor
        followsEndOfFile = editor.opensFollowingEnd
        preferredInitialContentSize = initialSize
        needsInitialExpandedFrame = true
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: initialSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = document.displayName
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.backgroundColor = LighTxtTheme.windowBackground
        window.sharingType = .readOnly
        window.minSize = NSSize(width: 1_000, height: 560)
        window.collectionBehavior = [.fullScreenPrimary, .managed]
        // AppKit manages tab groups and keeps each document independent.
        window.tabbingIdentifier = "app.lightext.LighTxt.document"
        window.tabbingMode = LighTxtSettings.shared.files.openIn.tabbingMode
        window.contentViewController = editorViewController
        // Do not attach AppKit frame autosave here. Older releases persisted a
        // 700 × 460 fitting frame and AppKit reapplied it every time the
        // document was shown, overriding the intended expanded workspace.

        super.init(window: window)
        window.delegate = self
        shouldCascadeWindows = true
        pendingRestoredMetadata = document.session.takeRestoredRecoveryMetadata()
        wireEditorLifecycleCallbacks()
        externalSaveObserver = NotificationCenter.default.addObserver(
            forName: .lighTxtSaveProgress,
            object: document,
            queue: .main
        ) { [weak self] note in
            guard note.userInfo?["sourceRebased"] as? Bool == true else { return }
            MainActor.assumeIsolated { self?.documentDidFinishSaving() }
        }
    }

    private static func initialContentSize() -> NSSize {
        guard let visible = NSScreen.main?.visibleFrame ?? NSScreen.screens.first?.visibleFrame else {
            return NSSize(width: 1_400, height: 900)
        }
        // Nearly fill a laptop display without pinning edges or obscuring the
        // Dock/menu bar; larger displays cap at a calm 1400 × 900 workspace.
        return NSSize(
            width: min(1_400, floor(visible.width * 0.90)),
            height: min(900, floor(visible.height * 0.90))
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        inactiveResidentPurgeWorkItem?.cancel()
        if let externalSaveObserver { NotificationCenter.default.removeObserver(externalSaveObserver) }
    }

    override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        configureExternalFileMonitoring()
        if let metadata = pendingRestoredMetadata {
            pendingRestoredMetadata = nil
            applyRestoredMetadata(metadata)
        } else if needsInitialExpandedFrame, let window {
            // NSDocument performs one final fitting-size pass when it first
            // shows a controller. Apply the expanded default after that pass,
            // exactly once, so subsequent deliberate resizing is preserved.
            window.setContentSize(preferredInitialContentSize)
            window.center()
            needsInitialExpandedFrame = false
        }
        window?.makeKeyAndOrderFront(sender)
        editorViewController.focusCurrentPresentation()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        inactiveResidentPurgeWorkItem?.cancel()
        inactiveResidentPurgeWorkItem = nil
#if LIGHTXT_RUNTIME_QA
        let wasResidentPresentationPurged = editorViewController.qaIsResidentPresentationPurged
#endif
        editorViewController.reactivateAfterResidentPurge()
#if LIGHTXT_RUNTIME_QA
        if wasResidentPresentationPurged,
           !editorViewController.qaIsResidentPresentationPurged {
            runtimeQAResidentReactivationCount += 1
        }
#endif
        if let document = document as? LighTxtDocument {
            LighTxtDocumentController.active?.noteDocumentActivated(document)
        }
        editorViewController.refreshChrome()
    }

    func windowDidResignKey(_ notification: Notification) {
        scheduleInactiveResidentPurge()
    }

    func windowDidMiniaturize(_ notification: Notification) {
        scheduleInactiveResidentPurge()
    }

    func windowDidMove(_ notification: Notification) {
        editorViewController.persistRecoveryMetadata()
    }

    func windowDidResize(_ notification: Notification) {
        editorViewController.persistRecoveryMetadata()
    }

    func rememberFilePosition() {
        guard LighTxtSettings.shared.files.rememberPositions,
              let url = (document as? LighTxtDocument)?.fileURL else { return }
        editorViewController.readingPosition?.save(for: url)
    }

    func windowWillClose(_ notification: Notification) {
        rememberFilePosition()
        inactiveResidentPurgeWorkItem?.cancel()
        inactiveResidentPurgeWorkItem = nil
        externalFileMonitor?.stop()
        externalFileMonitor = nil
        editorViewController.prepareForWindowClose()
        LighTxtDocumentController.active?.documentWindowDidClose()
    }

    private func scheduleInactiveResidentPurge() {
        inactiveResidentPurgeWorkItem?.cancel()
        inactiveResidentPurgeWorkItem = nil
        guard let document = document as? LighTxtDocument else { return }
        // A Parquet document owns a live DuckDB snapshot and a small bounded
        // page cache. Keep both resident while its window is merely inactive;
        // reopening the path on focus could observe a newer disk revision
        // before the user has chosen the explicit Reload action.
        guard document.session.syntaxFileType != .parquet else { return }
        let documentByteCount = document.session.byteCount
#if LIGHTXT_RUNTIME_QA
        let shouldSchedule = runtimeQAInactivePurgeMinimumByteCount.map {
            documentByteCount >= $0
        } ?? InactiveDocumentPurgePolicy.shouldSchedule(
            documentByteCount: documentByteCount
        )
#else
        let shouldSchedule = InactiveDocumentPurgePolicy.shouldSchedule(
            documentByteCount: documentByteCount
        )
#endif
        guard shouldSchedule else { return }

        let work = DispatchWorkItem { [weak self] in
            self?.performInactiveResidentPurge()
        }
        inactiveResidentPurgeWorkItem = work
#if LIGHTXT_RUNTIME_QA
        let delay = runtimeQAInactivePurgeDelay ?? InactiveDocumentPurgePolicy.delay
#else
        let delay = InactiveDocumentPurgePolicy.delay
#endif
        DispatchQueue.main.asyncAfter(
            deadline: .now() + delay,
            execute: work
        )
    }

    private func performInactiveResidentPurge() {
        inactiveResidentPurgeWorkItem = nil
        guard let window,
              let document = document as? LighTxtDocument else { return }
        let conditions = InactiveDocumentPurgeConditions(
            isKeyWindow: window.isKeyWindow,
            hasAttachedSheet: window.attachedSheet != nil,
            hasPendingNavigation: pendingNavigation != nil,
            isSaving: document.isSaving,
            isBulkEditing: document.session.isBulkEditing,
            isExporting: editorViewController.isExportingCurrentView
                || editorViewController.isPreparingDocumentOutput
        )
        guard InactiveDocumentPurgePolicy.canPurge(conditions) else {
            if conditions.isKeyWindow { return }
            scheduleInactiveResidentPurge()
            return
        }
        let accepted = editorViewController.purgeRebuildableResidentMemory()
#if LIGHTXT_RUNTIME_QA
        runtimeQAInactivePurgeAttemptCount += 1
        if accepted, editorViewController.qaIsResidentPresentationPurged {
            runtimeQAInactivePurgeAcceptedCount += 1
        }
#endif
        if !accepted {
            scheduleInactiveResidentPurge()
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard pendingNavigation == nil, !isReloadingFromDisk else {
            NSSound.beep()
            return false
        }
        return editorViewController.commitPendingPresentationEdit()
    }

    private func applyRestoredMetadata(_ metadata: RecoveryMetadata) {
        if let saved = metadata.window?.frame,
           let window,
           let frame = Self.safeRestoredFrame(saved, for: window) {
            window.setFrame(frame, display: true)
            needsInitialExpandedFrame = false
        }
        editorViewController.applyRestoredMetadata(metadata)
    }

    private static func safeRestoredFrame(
        _ saved: RecoveryWindowMetadata.Frame,
        for window: NSWindow
    ) -> NSRect? {
        let requested = NSRect(
            x: CGFloat(saved.x),
            y: CGFloat(saved.y),
            width: CGFloat(saved.width),
            height: CGFloat(saved.height)
        )
        guard requested.width.isFinite,
              requested.height.isFinite,
              requested.width > 0,
              requested.height > 0 else { return nil }

        let screens = NSScreen.screens
        let intersecting = screens.max { lhs, rhs in
            lhs.visibleFrame.intersection(requested).width
                * lhs.visibleFrame.intersection(requested).height
                < rhs.visibleFrame.intersection(requested).width
                * rhs.visibleFrame.intersection(requested).height
        }
        let screen = intersecting.flatMap { candidate in
            candidate.visibleFrame.intersects(requested) ? candidate : nil
        } ?? NSScreen.main ?? screens.first
        guard let visible = screen?.visibleFrame else { return requested }

        let size = NSSize(
            width: min(visible.width, max(window.minSize.width, requested.width)),
            height: min(visible.height, max(window.minSize.height, requested.height))
        )
        return NSRect(
            x: min(max(requested.minX, visible.minX), visible.maxX - size.width),
            y: min(max(requested.minY, visible.minY), visible.maxY - size.height),
            width: size.width,
            height: size.height
        )
    }

    /// Reuses this NSDocument and NSWindow for an external Open request. The
    /// AppKit review is asynchronous so a large save completes before the old
    /// session is released, and Cancel leaves every bit of current UI intact.
    func navigateToDocument(
        at url: URL,
        openOptions: DocumentOpenOptions = DocumentOpenOptions(),
        completion: ((LighTxtDocument?, Error?) -> Void)? = nil
    ) {
        guard pendingNavigation == nil,
              let document = document as? LighTxtDocument,
              !document.isSaving,
              !document.session.isBulkEditing else {
            NSSound.beep()
            completion?(nil, LighTxtSessionError.saveInProgress)
            return
        }
        let target = url.standardizedFileURL
        if document.fileURL?.standardizedFileURL == target,
           openOptions == DocumentOpenOptions() {
            window?.makeKeyAndOrderFront(nil)
            completion?(document, nil)
            return
        }
        guard editorViewController.commitPendingPresentationEdit() else {
            completion?(nil, CocoaError(.validationMissingMandatoryProperty))
            return
        }
        // The engine is the source of truth. Reconcile a mutation whose UI
        // callback may still be queued (for example, a bounded large paste)
        // before asking NSDocument whether a save review is required.
        if document.session.isEdited, !document.isDocumentEdited {
            document.updateChangeCount(.changeDone)
        }
        guard document.session.beginDocumentNavigationReview() else {
            NSSound.beep()
            completion?(nil, LighTxtSessionError.documentNavigationInProgress)
            return
        }

        pendingNavigation = (target, openOptions, completion)
        document.canClose(
            withDelegate: self,
            shouldClose: #selector(navigationReviewDidFinish(_:shouldClose:contextInfo:)),
            contextInfo: nil
        )
    }

    @objc private func navigationReviewDidFinish(
        _ reviewedDocument: NSDocument,
        shouldClose: Bool,
        contextInfo: UnsafeMutableRawPointer?
    ) {
        guard let pending = pendingNavigation,
              let currentDocument = document as? LighTxtDocument,
              reviewedDocument === currentDocument else { return }

        guard shouldClose, let document = reviewedDocument as? LighTxtDocument else {
            pendingNavigation = nil
            (reviewedDocument as? LighTxtDocument)?.session.endDocumentNavigationReview()
            pending.completion?(nil, CocoaError(.userCancelled))
            return
        }

        rememberFilePosition()
        document.replaceContentsForNavigation(with: pending.url, openOptions: pending.openOptions) { [weak self] error in
            self?.pendingNavigation = nil
            if let error {
                document.session.endDocumentNavigationReview()
                pending.completion?(nil, error)
                return
            }
            self?.installFreshEditor(for: document)
            self?.restartExternalFileMonitoring()
            LighTxtDocumentController.active?.noteNewRecentDocumentURL(pending.url)
            pending.completion?(document, nil)
        }
    }

    private func installFreshEditor(for document: LighTxtDocument, reloadPresentation: OpeningPresentation? = nil) {
        editorViewController.prepareForWindowClose()
        let replacement = LighTxtEditorViewController(document: document, reloadPresentation: reloadPresentation)
        if reloadPresentation == nil { followsEndOfFile = replacement.opensFollowingEnd }
        editorViewController = replacement
        let preservedFrame = window?.frame
        window?.contentViewController = replacement
        if let preservedFrame {
            window?.setFrame(preservedFrame, display: true)
        }
        window?.title = document.displayName
        window?.representedURL = document.fileURL
        window?.isDocumentEdited = false
        wireEditorLifecycleCallbacks()
        replacement.focusCurrentPresentation()
    }

    private func wireEditorLifecycleCallbacks() {
        editorViewController.documentDirtyStateDidChange = { [weak self] isDirty in
            self?.externalFileMonitor?.setDocumentIsClean(!isDirty)
        }
        editorViewController.documentErrorHandler = { [weak self] error in
            self?.handleDocumentError(error) ?? false
        }
        editorViewController.reloadFromDiskRequested = { [weak self] in
            self?.requestReloadFromDisk()
        }
    }

    private func configureExternalFileMonitoring() {
        guard externalFileMonitor == nil,
              let document = document as? LighTxtDocument,
              let url = document.fileURL,
              !document.session.isScratchDocument else { return }
        do {
            let monitor = try ExternalFileMonitor(
                url: url,
                deliveryQueue: .main,
                documentIsClean: !document.session.isEdited,
                pinnedState: document.session.engine.pinnedFileState,
                onFailure: { [weak self] error in
                    MainActor.assumeIsolated {
                        self?.editorViewController.showStatusError(error.localizedDescription)
                    }
                },
                onChange: { [weak self] change in
                    MainActor.assumeIsolated { self?.receiveExternalFileChange(change) }
                }
            )
            externalFileMonitor = monitor
            monitor.start()
        } catch {
            editorViewController.showStatusError(error.localizedDescription)
        }
    }

    private func restartExternalFileMonitoring() {
        externalFileMonitor?.stop()
        externalFileMonitor = nil
        externalChangeDecisions.reset()
        latestExternalFileChange = nil
        editorViewController.dismissExternalChange()
        configureExternalFileMonitoring()
    }

    private func documentDidFinishSaving() {
        guard let document = document as? LighTxtDocument, let url = document.fileURL else { return }
        if externalFileMonitor?.url.standardizedFileURL != url.standardizedFileURL {
            restartExternalFileMonitoring()
        } else {
            externalFileMonitor?.setDocumentIsClean(!document.session.isEdited && !document.isDocumentEdited)
            guard let pinned = document.session.engine.pinnedFileState,
                  (try? externalFileMonitor?.acknowledgeCurrentFileState(matching: pinned)) == true else { return }
            acknowledgeNSDocumentMetadata(for: pinned)
            externalChangeDecisions.reset()
            latestExternalFileChange = nil
            editorViewController.dismissExternalChange()
        }
    }

    private func receiveExternalFileChange(_ change: ExternalFileChange) {
        guard let document = document as? LighTxtDocument else { return }
        externalFileMonitor?.setDocumentIsClean(!document.session.isEdited)
        let documentIsCurrentlyClean = !document.session.isEdited
            && !document.isDocumentEdited
        guard externalChangeDecisions.beginDecision(for: change) else { return }
        latestExternalFileChange = change

        // NSDocument also compares this token during ordinary AppKit activity.
        // The piece-table fingerprint remains the authoritative save guard, so
        // acknowledging the observed metadata here prevents a competing native
        // OK-only warning without permitting an unsafe overwrite.
        acknowledgeNSDocumentMetadata(for: change.current)

        // Parquet View is an explicitly refreshed snapshot. Even when the
        // document is clean and automatic reload is enabled globally, retain
        // the current table and let the user choose Reload or Don’t Reload for
        // this exact disk revision.
        let retainsExplicitParquetSnapshot = document.session.syntaxFileType == .parquet
        if !retainsExplicitParquetSnapshot,
           change.current != nil,
           change.documentWasClean,
           documentIsCurrentlyClean,
           (automaticallyReloadsCleanFiles || (followsEndOfFile && change.followEOFRange != nil)) {
            if !performReloadFromDisk(
                scrollToEnd: followsEndOfFile && change.followEOFRange != nil,
                resolving: change
            ) {
                presentExternalFileDecision(change)
            }
            return
        }

        presentExternalFileDecision(change)
    }

    private func presentExternalFileDecision(_ change: ExternalFileChange) {
#if LIGHTXT_RUNTIME_QA
        runtimeQAExternalChangePresentationCount += 1
#endif
        var rescue: (() -> Void)?
        if let document = document as? LighTxtDocument, document.session.isEdited,
           (try? document.session.engine.snapshot().originalFileIsUnavailable) == true {
            rescue = { [weak self] in self?.exportLocalEdits() }
        }
        editorViewController.presentExternalChange(
            change, onExportEdits: rescue,
            onReload: { [weak self] in self?.requestReloadFromDisk(resolving: change) },
            onKeep: { [weak self] in self?.declineExternalFileChange(change) },
            onSaveAs: { [weak self] in
                guard let document = self?.document as? LighTxtDocument else { return }
                document.saveAs(nil)
            }
        )
    }

    /// A user-initiated Save As can fail after the conflict banner was dismissed.
    /// Restore its rescue action even for an already acknowledged disk revision.
    func offerLocalEditExportAfterSaveFailure() {
        guard let document = document as? LighTxtDocument, document.session.isEdited,
              let source = document.fileURL,
              (try? document.session.engine.snapshot().originalFileIsUnavailable) == true else { return }
        let current = try? ExternalFileState.inspect(at: source)
        let change = ExternalFileChange(previous: externalFileMonitor?.baselineState, current: current,
                                        kind: current == nil ? .removed : .modified, documentWasClean: false)
        presentExternalFileDecision(change)
    }

    private func exportLocalEdits() {
        guard !isExportingLocalEdits, let window, let document = document as? LighTxtDocument,
              let source = document.fileURL else { return }
        let panel = NSSavePanel()
        panel.title = "Export Local Edits"
        panel.prompt = "Export"
        panel.message = "This JSON Lines file contains your edited bytes. Rebuilding the whole document also requires a byte-identical copy of the original file."
        panel.nameFieldStringValue = source.lastPathComponent + ".local-edits.jsonl"
        panel.isExtensionHidden = false
        panel.canCreateDirectories = true
        panel.beginSheetModal(for: window) { [weak self, weak document] response in
            guard response == .OK, let self, let document, let destination = panel.url else { return }
            do {
                let snapshot = try document.session.engine.snapshot()
                let access = destination.startAccessingSecurityScopedResource()
                let expected: FileFingerprint?
                do {
                    expected = try TabularExportSink.expectedDestination(at: destination)
                } catch {
                    if access { destination.stopAccessingSecurityScopedResource() }
                    throw error
                }
                isExportingLocalEdits = true
                editorViewController.showStatus("Exporting local edits…")
                Task { [weak self] in
                    let result = await Task.detached(priority: .userInitiated) {
                        defer { if access { destination.stopAccessingSecurityScopedResource() } }
                        return Result {
                            try LocalEditExport.write(snapshot: snapshot, sourceURL: source, to: destination,
                                                      expectedDestination: expected)
                        }
                    }.value
                    guard let self else { return }
                    isExportingLocalEdits = false
                    switch result {
                    case .success: editorViewController.showStatus("Local edits exported to " + destination.lastPathComponent)
                    case .failure(let error): window.presentError(error)
                    }
                }
            } catch {
                window.presentError(error)
            }
        }
    }

    private func declineExternalFileChange(_ change: ExternalFileChange) {
        externalChangeDecisions.decline(change)
        acknowledgeNSDocumentMetadata(for: change.current)
        editorViewController.dismissExternalChange()
        editorViewController.showStatus(
            "Keeping the current version; a later disk change will be shown."
        )
    }

    /// Returns true when an editor/session error was consumed by the unified
    /// external-change workflow. In particular, `fileChangedExternally` must
    /// never fall through to AppKit's generic OK-only error presentation.
    private func handleDocumentError(_ error: Error) -> Bool {
        guard let coreError = error as? LighTxtCoreError,
              case .fileChangedExternally = coreError else { return false }
        guard let document = document as? LighTxtDocument,
              let url = document.fileURL else {
            editorViewController.showStatusError(error.localizedDescription)
            return true
        }

        do {
            let current = try ExternalFileState.inspect(at: url)
            let documentIsClean = !document.session.isEdited
                && !document.isDocumentEdited
            let change: ExternalFileChange
            if let latestExternalFileChange,
               latestExternalFileChange.current == current {
                change = latestExternalFileChange
            } else if let classified = ExternalFileChange.classify(
                previous: externalFileMonitor?.baselineState,
                current: current,
                documentWasClean: documentIsClean
            ) {
                change = classified
            } else {
                // The monitor updates its baseline before delivering on the
                // main queue. A failed editor read can therefore arrive in the
                // narrow interval where both states already compare equal.
                change = ExternalFileChange(
                    previous: externalFileMonitor?.baselineState,
                    current: current,
                    kind: current == nil ? .removed : .modified,
                    documentWasClean: documentIsClean
                )
            }
            receiveExternalFileChange(change)
        } catch {
            editorViewController.showStatusError(error.localizedDescription)
        }
        return true
    }

    private func acknowledgeNSDocumentMetadata(for state: ExternalFileState?) {
        guard let document = document as? LighTxtDocument else { return }
        guard let state else {
            document.fileModificationDate = nil
            return
        }
        let seconds = TimeInterval(state.modificationTime.seconds)
        let fractional = TimeInterval(state.modificationTime.nanoseconds) / 1_000_000_000
        document.fileModificationDate = Date(timeIntervalSince1970: seconds + fractional)
    }

    func requestReloadFromDisk(resolving change: ExternalFileChange? = nil) {
        guard let document = document as? LighTxtDocument,
              document.fileURL != nil,
              !document.isSaving,
              !document.session.isBulkEditing else {
            NSSound.beep()
            return
        }
        guard editorViewController.commitPendingPresentationEdit() else { return }
        guard document.session.isEdited || document.isDocumentEdited else {
            _ = performReloadFromDisk(
                scrollToEnd: followsEndOfFile,
                resolving: change
            )
            return
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Reload and discard current edits?"
        alert.informativeText = "The version on disk will replace the unsaved version currently shown in LighTxt."
        alert.addButton(withTitle: "Reload")
        alert.addButton(withTitle: "Cancel")
        let finish: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            _ = self?.performReloadFromDisk(
                scrollToEnd: self?.followsEndOfFile == true,
                resolving: change
            )
        }
        if let window { alert.beginSheetModal(for: window, completionHandler: finish) }
        else { finish(alert.runModal()) }
    }

    @discardableResult
    private func performReloadFromDisk(
        scrollToEnd: Bool,
        resolving change: ExternalFileChange? = nil
    ) -> Bool {
        guard let document = document as? LighTxtDocument, let url = document.fileURL,
              !document.isSaving, !isReloadingFromDisk, pendingNavigation == nil,
              document.session.beginDocumentNavigationReview() else { return false }
        isReloadingFromDisk = true
        let requestedChange = change ?? latestExternalFileChange
        document.replaceContentsForNavigation(with: url, openOptions: document.session.reopenOptions) { [weak self] error in
            guard let self else { return }
            self.isReloadingFromDisk = false
            if let error {
                document.session.endDocumentNavigationReview()
                if let requestedChange, self.latestExternalFileChange == requestedChange {
                    self.presentExternalFileDecision(requestedChange)
                }
                if (error as? CocoaError)?.code != .userCancelled {
                    self.editorViewController.showStatusError(error.localizedDescription)
                    if !self.handleDocumentError(error) { self.window?.presentError(error) }
                }
                return
            }
            // Keep the user's current presentation on refresh. A growing log
            // must read the tail directly, even if sniffed as a CSV or JSON.
            let mode = self.editorViewController.presentationForReload(
                fileType: document.session.syntaxFileType, scrollToEnd: scrollToEnd
            )
            self.installFreshEditor(for: document, reloadPresentation: mode)
            if let latest = self.latestExternalFileChange, latest != requestedChange {
                self.presentExternalFileDecision(latest)
                return
            }
            if document.session.syntaxFileType == .parquet {
                if let pinnedState = editorViewController.pinnedParquetSourceFileState {
                    _ = try? externalFileMonitor?.acknowledgeCurrentFileState(
                        matching: pinnedState
                    )
                }
                // If the reader did not pin successfully, or the path already
                // moved on to another revision, retain the monitor baseline so
                // its scheduled sample presents that revision for consent.
            } else if let pinned = document.session.engine.pinnedFileState {
                _ = try? externalFileMonitor?.acknowledgeCurrentFileState(matching: pinned)
            }
            externalFileMonitor?.setDocumentIsClean(!document.session.isEdited && !document.isDocumentEdited)
            if let change = requestedChange {
                externalChangeDecisions.accept(change)
            } else {
                externalChangeDecisions.reset()
            }
            latestExternalFileChange = nil
            editorViewController.dismissExternalChange()
        }
        return true
    }

    func toggleFollowEndOfFile() {
        followsEndOfFile.toggle()
        if followsEndOfFile {
            editorViewController.scrollToEndOfDocument()
            editorViewController.showStatus("Following end of file")
        } else {
            editorViewController.showStatus("Stopped following end of file")
        }
    }

    func toggleAutomaticReloadCleanFiles() {
        automaticallyReloadsCleanFiles.toggle()
        editorViewController.showStatus(
            automaticallyReloadsCleanFiles
                ? "Automatic reload enabled for clean files"
                : "Automatic reload disabled"
        )
    }

    func exportCurrentView() {
        editorViewController.exportCurrentView()
    }

    func exportCurrentDocumentAsPDF() {
        editorViewController.exportCurrentDocumentAsPDF()
    }

    func printCurrentDocument() {
        editorViewController.printCurrentDocument()
    }

    func cancelExport() {
        editorViewController.cancelExport()
    }

#if LIGHTXT_RUNTIME_QA
    func qaConfigureInactiveResidentPurge(
        minimumDocumentByteCount: Int64,
        delay: TimeInterval
    ) {
        runtimeQAInactivePurgeMinimumByteCount = max(0, minimumDocumentByteCount)
        runtimeQAInactivePurgeDelay = max(0, delay)
        runtimeQAInactivePurgeAttemptCount = 0
        runtimeQAInactivePurgeAcceptedCount = 0
        runtimeQAResidentReactivationCount = 0
    }

    var qaIsResidentPresentationPurged: Bool {
        editorViewController.qaIsResidentPresentationPurged
    }

    func qaPrepareCSVExportProbe(_ probe: @escaping () -> Void) {
        editorViewController.qaPrepareCSVExportProbe(probe)
    }

    var qaIsExportControlReady: Bool {
        editorViewController.qaIsExportControlReady
    }

    func qaActivateExportControl() {
        editorViewController.qaActivateExportControl()
    }

    func qaPrepareDocumentOutputProbes(
        exportPDF: (() -> Void)?,
        print: (() -> Void)?
    ) {
        editorViewController.qaPrepareDocumentOutputProbes(
            exportPDF: exportPDF,
            print: print
        )
    }

    var qaCanExportCurrentDocumentAsPDF: Bool {
        editorViewController.qaCanExportCurrentDocumentAsPDF
    }

    var qaCanPrintCurrentDocument: Bool {
        editorViewController.qaCanPrintCurrentDocument
    }

    func qaActivatePDFExport() {
        editorViewController.qaActivatePDFExport()
    }

    func qaActivatePrint() {
        editorViewController.qaActivatePrint()
    }

    var qaIsReloadControlReady: Bool {
        editorViewController.qaIsReloadControlReady
    }

    var qaIsParquetTableReady: Bool {
        editorViewController.qaIsParquetTableReady
    }

    var qaIsCSVMemoryControlReady: Bool {
        editorViewController.qaIsCSVMemoryControlReady
    }

    func qaActivateCSVMemoryControl() {
        editorViewController.qaActivateCSVMemoryControl()
    }

    var qaIsCSVInMemoryTableReady: Bool {
        editorViewController.qaIsCSVInMemoryTableReady
    }

    func qaReturnToFileBackedCSV() {
        editorViewController.qaReturnToFileBackedCSV()
    }

    func qaActivateReloadControl() {
        editorViewController.qaActivateReloadControl()
    }

    func qaBeginCSVFind(query: String) {
        editorViewController.qaBeginCSVFind(query: query)
    }

    var qaCSVFindResultCount: Int? {
        editorViewController.qaCSVFindResultCount
    }

    var qaCSVFindSupportsReplace: Bool {
        editorViewController.qaCSVFindSupportsReplace
    }

    var qaCSVFocusedMatchRange: Range<Int64>? {
        editorViewController.qaCSVFocusedMatchRange
    }

    var qaCSVSelectedDisplayedRow: Int {
        editorViewController.qaCSVSelectedDisplayedRow
    }

    var qaCSVFindResultSubtitles: [String] {
        editorViewController.qaCSVFindResultSubtitles
    }

    var qaCSVCollapseAllIsHidden: Bool {
        editorViewController.qaCSVCollapseAllIsHidden
    }

    var qaCSVFindStatus: String {
        editorViewController.qaCSVFindStatus
    }

    var qaCSVFindIsClosed: Bool {
        editorViewController.qaCSVFindIsClosed
    }

    func qaCSVFindNext() {
        editorViewController.qaCSVFindNext()
    }

    func qaActivateCSVFindResult(at index: Int) {
        editorViewController.qaActivateCSVFindResult(at: index)
    }

    func qaCSVReplaceCurrent(with replacement: String) {
        editorViewController.qaCSVReplaceCurrent(with: replacement)
    }

    func qaCSVReplaceAll(with replacement: String) {
        editorViewController.qaCSVReplaceAll(with: replacement)
    }

    func qaCloseCSVFind() {
        editorViewController.qaCloseCSVFind()
    }

    var qaExternalChangeBannerIsVisible: Bool {
        editorViewController.qaExternalChangeBannerIsVisible
    }

    var qaExternalChangeActionTitles: (reload: String, keep: String) {
        editorViewController.qaExternalChangeActionTitles
    }

    var qaExternalChangePresentationCount: Int {
        runtimeQAExternalChangePresentationCount
    }

    func qaActivateDontReload() {
        editorViewController.qaActivateDontReload()
    }

    func qaActivateExternalReload() {
        editorViewController.qaActivateExternalReload()
    }

    func qaDeliverDocumentError(_ error: Error) {
        editorViewController.qaDeliverDocumentError(error)
    }
#endif
}

@MainActor
final class LighTxtEditorViewController: NSViewController, FindBarViewDelegate, StructureSidebarDelegate, NSSplitViewDelegate, NSMenuItemValidation {
    private static let largeCSVSearchThreshold: Int64 = 250 * 1_024 * 1_024
    private static let largeCSVInteractiveMatchLimit = 100

    let editorView = VirtualTextEditorView()

    private weak var document: LighTxtDocument?
    private let session: LighTxtDocumentSession
    private let header = DocumentHeaderView()
    private let findBar = FindBarView()
    private let externalChangeBanner = ExternalChangeBannerView()
    private let statusBar = DocumentStatusBar()
    private let structureSidebar = StructureSidebarView()
    private let searchResultsSidebar = StructureSidebarView()
    private let searchContextSidebar = StructureSidebarView()
    private lazy var navigationHost = DocumentNavigationView(
        outline: structureSidebar,
        results: searchResultsSidebar
    )
    private let workspaceSplitView = LighTxtWorkspaceSplitView()
    private let primaryContentHost = NSView()
    private lazy var markdownPreviewView: MarkdownPreviewView = {
        let preview = MarkdownPreviewView()
        preview.onStatusChange = { [weak self] text, busy in
            self?.statusBar.setState(text, busy: busy)
        }
        return preview
    }()
    private lazy var csvTableView: CSVTableView = {
        let table = CSVTableView()
        table.onStatusChange = { [weak self] text, busy in
            guard let self else { return }
            if !busy, let notice = self.session.readOnlyNotice {
                self.statusBar.setState(
                    notice,
                    busy: self.session.isSourceEncodingValidationPending,
                    isError: self.session.readOnlyNoticeIsError
                )
            } else {
                self.statusBar.setState(text, busy: busy)
            }
            self.refreshExportAvailability()
        }
        table.onPositionChange = { [weak self] row, selected, total in
            guard let self, self.isCSVViewPresentation else { return }
            self.statusBar.updateTablePosition(row: row, selectedRowCount: selected, totalRows: total)
            self.statusBar.configureRowNavigation(currentRow: row, totalRows: Int64(total), enabled: total > 0)
        }
        table.onEditingRegistrationChange = { [weak self, weak table] isEditing in
            guard let self, let table, let document = self.document else { return }
            if isEditing {
                document.objectDidBeginEditing(table)
            } else {
                document.objectDidEndEditing(table)
            }
            self.refreshChrome()
        }
        table.onLoadInMemoryRequest = { [weak self] delimiter, firstRowIsHeader, columnNames in
            self?.requestLoadCSVInMemory(
                delimiter: delimiter,
                firstRowIsHeader: firstRowIsHeader,
                columnNames: columnNames
            )
        }
        return table
    }()
    private lazy var parquetTableView: ParquetTableView = {
        let table = ParquetTableView()
        table.onStatusChange = { [weak self] text, busy, isError in
            guard let self else { return }
            self.statusBar.setState(text, busy: busy, isError: isError)
            self.refreshExportAvailability()
        }
        table.onPositionChange = { [weak self] row, selected, total in
            guard let self, self.presentationMode == .view,
                  self.session.syntaxFileType == .parquet || self.isCSVInMemoryPresentation else { return }
            self.statusBar.updateTablePosition(row: row, selectedRowCount: selected, totalRows: total)
            self.statusBar.configureRowNavigation(currentRow: row, totalRows: Int64(total), enabled: total > 0)
        }
        table.onSourceChanged = { [weak self] in
            guard let self,
                  self.session.syntaxFileType == .parquet,
                  let url = self.document?.fileURL else { return }
            _ = self.documentErrorHandler?(
                LighTxtCoreError.fileChangedExternally(path: url.path)
            )
            self.refreshExportAvailability()
        }
        table.onReturnToFileBackedCSV = { [weak self] in
            self?.returnToFileBackedCSV()
        }
        table.onCSVInMemoryLoadFailure = { [weak self] error in
            self?.handleCSVInMemoryLoadFailure(error)
        }
        return table
    }()
    private lazy var prettifiedViewportView = PrettifiedViewportView()
    private lazy var documentPDFOutputCoordinator: DocumentPDFOutputCoordinator = {
        let coordinator = DocumentPDFOutputCoordinator()
        coordinator.onStatusChange = { [weak self] text, busy, isError in
            self?.statusBar.setState(text, busy: busy, isError: isError)
        }
        coordinator.onBusyChange = { [weak self] _ in
            self?.refreshChrome()
        }
        return coordinator
    }()
    private weak var installedPrimaryContentView: NSView?
    private lazy var headerHeight = header.heightAnchor.constraint(equalToConstant: LighTxtSettings.shared.density.headerHeight)
    private lazy var statusHeight = statusBar.heightAnchor.constraint(equalToConstant: LighTxtSettings.shared.density.statusHeight)
    private var findHeightConstraint: NSLayoutConstraint!
    private var externalBannerHeightConstraint: NSLayoutConstraint!
    private var structureIsVisible = false
    private var editModeStructureWasVisible = false
    private var presentationMode: DocumentPresentationMode = .edit
    private var isCSVInMemoryMode = false
#if LIGHTXT_RUNTIME_QA
    private var runtimeQAExportProbe: (() -> Void)?
    private var runtimeQAPDFExportProbe: (() -> Void)?
    private var runtimeQAPrintProbe: (() -> Void)?
    private var runtimeQAResultPublicationCount = 0
#endif
    private var preferredStructureWidth: CGFloat = 340
    private var sidebarShowsSearchResults = false {
        didSet { navigationHost.showsResults = sidebarShowsSearchResults }
    }
    private var searchPreviewGeneration: UInt64 = 0
    private var searchPreviewCancellation: CancellationToken?
    private var sourceHighlightSearch: DocumentSearchController?
    private var viewSearchOriginRange: Range<Int64>?
    private var structureSearchResultsByRange: [Range<Int64>: StructureSearchResult] = [:]
    private var focusedStructureSearchRange: Range<Int64>?
    private var hasPublishedCSVFindAll = false
    private var isPublishingCSVFindAll = false
    private var pendingCSVReplaceCurrent: String?
    private var isReplacingCSVSearchMatch = false
    private var isAdvancingAfterCSVReplace = false
    private var preferredCSVSearchFocusRange: Range<Int64>?
    private var skipNextCSVSidebarRevealRange: Range<Int64>?
    private var saveObserver: NSObjectProtocol?
    private let jsonStructureController = JSONStructureController()
    private var jsonExportCancellation: CancellationToken?
    private let jsonPageSize = 256
    private var jsonKnownRevision: UInt64?
    private var jsonRebuildWork: DispatchWorkItem?
    private var jsonNodeBySidebarIdentifier: [String: JSONStructureNode] = [:]
    private var jsonParentIdentifierBySidebarIdentifier: [String: String] = [:]
    private var jsonPathComponentBySidebarIdentifier: [String: JSONSidebarPathComponent] = [:]
    private var jsonRootSidebarIdentifier: String?
    private var jsonCursorByParentIdentifier: [String: JSONStructureChildrenCursor] = [:]
    private var jsonLoadingParents: Set<String> = []
    private var jsonLoadMoreParentByIdentifier: [String: String] = [:]
    private var jsonPresentedGeneration: UInt64?
    private var jsonSidebarRequestGeneration: UInt64 = 0
    private var firstDisplayedJSONRecord: Int64 = 1
    private var revealFirstJSONRecordAfterJump = false
    private var pendingEditRevealRange: Range<Int64>?
    private var lastEditorViewport: Range<Int64> = 0..<0
    private var lastSelectionRange: Range<Int64> = 0..<0
    private var currentLine: Int64 = 1
    private var currentColumn = 1
    private var detachedEditorPresentationState: VirtualTextEditorPresentationState?
    private var observedSyntaxFileType: SyntaxFileType
    private var syntaxChangedDuringSave = false
    private var prettifyGeneration: UInt64 = 0
    private var prettifyCancellation: CancellationToken?
    private var prettifySourceRevision: UInt64?
    private let openingPresentation: OpeningPresentation
    private var openingPosition: RememberedFilePosition?
    private var waitingToPrettify = false
    private var pendingPrettifiedY: CGFloat?
    private var pendingTreeAnchor: (byte: Int64, record: Int64?, remainingPages: Int)?
    var opensFollowingEnd: Bool { openingPresentation == .follow }

    private var isPrettifyPreviewActive: Bool {
        installedPrimaryContentView === prettifiedViewportView
    }

    /// Optional rendered-content integrations can replace the primary pane
    /// after this callback. The chrome and split view do not depend on a JSON,
    /// Markdown, or CSV parser.
    var presentationModeDidChange: ((DocumentPresentationMode) -> Void)?
    var documentDirtyStateDidChange: ((Bool) -> Void)?
    var reloadFromDiskRequested: (() -> Void)?
    /// Return true when the owning window consumed an error through a richer
    /// document workflow and generic AppKit presentation must be skipped.
    var documentErrorHandler: ((Error) -> Bool)?

    convenience init(document: LighTxtDocument) {
        self.init(document: document, reloadPresentation: nil)
    }

    fileprivate init(document: LighTxtDocument, reloadPresentation: OpeningPresentation?) {
        self.document = document
        self.session = document.session
        self.observedSyntaxFileType = document.session.syntaxFileType
        let preferences = LighTxtSettings.shared.files
        openingPresentation = reloadPresentation ?? OpeningPresentation(document: document, preferences: preferences)
        if preferences.rememberPositions, reloadPresentation == nil,
           document.session.restoredRecoveryMetadata == nil, let url = document.fileURL {
            openingPosition = RememberedFilePosition.load(for: url)
        }
        super.init(nibName: nil, bundle: nil)
    }

    fileprivate func presentationForReload(fileType: SyntaxFileType, scrollToEnd: Bool) -> OpeningPresentation {
        if scrollToEnd, fileType != .parquet { return .end }
        if fileType != session.syntaxFileType { return Self.prefersViewMode(for: fileType) ? .view : .source }
        if presentationMode == .view { return .view }
        return isPrettifyPreviewActive ? .prettified : .source
    }

    var readingPosition: RememberedFilePosition? {
        guard isViewLoaded else { return nil }
        if presentationMode == .edit {
            if isPrettifyPreviewActive, let detachedEditorPresentationState {
                return .prettified(byte: detachedEditorPresentationState.anchorByteOffset,
                                   vertical: prettifiedViewportView.verticalScrollPosition)
            }
            let state = editorView.capturePresentationState()
            return .source(byte: state.anchorByteOffset, horizontal: state.horizontalOffset)
        }
        if let preview = installedPrimaryContentView as? MarkdownPreviewView {
            return .markdown(byte: preview.currentSourceOffset)
        }
        if let table = installedPrimaryContentView as? CSVTableView, let row = table.firstVisibleRow {
            return .table(row: row)
        }
        if let table = installedPrimaryContentView as? ParquetTableView, let row = table.firstVisibleRow {
            return .table(row: row)
        }
        guard session.syntaxFileType.hasJSONTree,
              let anchor = structureSidebar.firstVisibleTreePosition else { return nil }
        let record = session.syntaxFileType == .jsonLines
            ? firstDisplayedJSONRecord + Int64(anchor.rootChildIndex) : nil
        return .tree(byte: anchor.byte, record: record)
    }

    private func prepareOpeningPosition() {
        switch openingPresentation {
        case .end, .follow:
            editorView.initialSourcePosition = (session.byteCount, nil)
        case .source, .prettified:
            switch openingPosition {
            case let .source(byte, horizontal):
                editorView.initialSourcePosition = (byte, horizontal)
            case let .prettified(byte, vertical):
                editorView.initialSourcePosition = (byte, nil)
                if openingPresentation == .prettified { pendingPrettifiedY = vertical }
            default: break
            }
        case .view:
            switch openingPosition {
            case let .markdown(byte) where session.syntaxFileType == .markdown:
                markdownPreviewView.initialSourceOffset = byte
            case let .tree(byte, record) where session.syntaxFileType.hasJSONTree:
                // Follow just one path through lazy pages. Never scan an entire
                // large array or reconstruct every previously expanded branch.
                pendingTreeAnchor = (byte, record, 4)
            default: break
            }
        }
    }

    private func openPrettifiedIfReady() {
        guard waitingToPrettify, !session.isSourceEncodingValidationPending else { return }
        waitingToPrettify = false
        guard session.canAccessSource, presentationMode == .edit, findBar.isHidden else { return }
        beginPrettifyPreview()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let saveObserver { NotificationCenter.default.removeObserver(saveObserver) }
        jsonExportCancellation?.cancel()
        jsonRebuildWork?.cancel()
        searchPreviewCancellation?.cancel()
        prettifyCancellation?.cancel()
    }

    func prepareForWindowClose() {
        stopSourceHighlights()
        jsonExportCancellation?.cancel()
        jsonExportCancellation = nil
        (view.window?.attachedSheet as? JSONArrayTablePanel)?.dismiss()
        jsonRebuildWork?.cancel()
        searchPreviewCancellation?.cancel()
        prettifyCancellation?.cancel()
        prettifyGeneration &+= 1
        documentPDFOutputCoordinator.cancel()
        (installedPrimaryContentView as? MarkdownPreviewView)?.deactivate()
        (installedPrimaryContentView as? CSVTableView)?.deactivate()
        (installedPrimaryContentView as? ParquetTableView)?.deactivate()
    }

    /// Releases only state that can be rebuilt from the immutable snapshot or
    /// file-backed indexes. User-visible projection state, undo history,
    /// recovery data, selection, and unsaved bytes remain authoritative.
    @discardableResult
    func purgeRebuildableResidentMemory() -> Bool {
        var accepted = editorView.purgeRebuildableResidentMemory()
            || editorView.hasPurgedRebuildableResidentMemory
        if let table = installedPrimaryContentView as? CSVTableView {
            accepted = (table.purgeRebuildableResidentMemory()
                || table.hasPurgedRebuildableResidentMemory) && accepted
        }
        if let table = installedPrimaryContentView as? ParquetTableView {
            accepted = (table.purgeRebuildableResidentMemory()
                || table.hasPurgedRebuildableResidentMemory) && accepted
        }
        guard accepted else { return false }

        sourceHighlightSearch?.cancel()
        _ = session.purgeRebuildableResidentMemory()
        if session.syntaxFileType.hasJSONTree {
            jsonRebuildWork?.cancel()
            jsonRebuildWork = nil
            if jsonStructureController.isBuilding {
                jsonStructureController.cancel()
            }
            jsonStructureController.purgeRebuildableResidentMemory()
        }
        return true
    }

    /// Rehydrates only the prior bounded viewport/page and resumes lazy index
    /// warmup. Every callee is idempotent, so ordinary window activation is
    /// cheap when no inactive purge occurred.
    func reactivateAfterResidentPurge() {
        session.reactivateAfterResidentPurge()
        editorView.reactivateAfterResidentPurge()
        jsonStructureController.reactivateAfterResidentPurge()
        (installedPrimaryContentView as? CSVTableView)?.reactivateAfterResidentPurge()
        (installedPrimaryContentView as? ParquetTableView)?.reactivateAfterResidentPurge()
        if presentationMode == .view, session.syntaxFileType.hasJSONTree {
            startJSONStructureIfNeeded()
        }
    }

    override func loadView() {
        let root = NSView()
        view = root
        configureLayout()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        findBar.findDelegate = self
        NotificationCenter.default.addObserver(
            self, selector: #selector(searchPreferencesDidChange), name: .lighTxtSearchDidChange, object: nil
        )
        structureSidebar.delegate = self
        searchResultsSidebar.delegate = self
        searchContextSidebar.delegate = self
        navigationHost.onSelectResults = { [weak self] results in
            self?.selectNavigationTab(results: results)
        }
        prepareOpeningPosition()
        editorView.editorDelegate = session
        editorView.setTextEditable(!session.isReadOnly)
        statusBar.onGoToLine = { [weak self] position, completion in
            guard let self else { completion("This document is no longer open."); return }
            if self.presentationMode == .view, self.session.syntaxFileType == .jsonLines {
                guard let index = self.jsonStructureController.index,
                      index.recordCursor(forOneBasedRecord: position) != nil else {
                    completion("Enter a record number within this document.")
                    return
                }
                self.selectNavigationTab(results: false)
                self.presentJSONIndex(index, startingAtRecord: position)
                completion(nil)
            } else if self.presentationMode == .view, let table = self.installedPrimaryContentView as? CSVTableView {
                completion(table.jumpToDisplayedRow(position))
            } else if self.presentationMode == .view, let table = self.installedPrimaryContentView as? ParquetTableView {
                completion(table.jumpToDisplayedRow(position))
            } else {
                self.session.byteOffset(forOneBasedLine: position) { [weak self] result in
                    guard let self else { completion("This document is no longer open."); return }
                    switch result {
                    case .success(let offset?):
                        if self.isPrettifyPreviewActive { self.endPrettifyPreview(focusEditor: false) }
                        self.editorView.scrollTo(byteRange: offset..<offset, select: false)
                        completion(nil)
                        self.view.window?.makeFirstResponder(self.editorView)
                    case .success(nil): completion("Line \(position.formatted()) is beyond the end of this file.")
                    case .failure(let error): completion(error.localizedDescription)
                    }
                }
            }
        }
        header.onFind = { [weak self] in self?.showFindPanel(nil) }
        header.onStructure = { [weak self] in self?.toggleStructure(nil) }
        header.onExport = { [weak self] in self?.exportCurrentView() }
        header.onReload = { [weak self] in self?.reloadFromDiskRequested?() }
        header.onOpenFolder = { [weak self] url in
            let workspace = NSWorkspace.shared
            guard !workspace.open(url) else { return }

            // A sandboxed document grant may not authorize opening ancestor
            // folders directly. Revealing the next breadcrumb item still opens
            // the clicked folder itself, without retaining a folder grant.
            let folderComponents = url.standardizedFileURL.pathComponents
            let documentComponents = self?.document?.fileURL?.standardizedFileURL.pathComponents ?? []
            if documentComponents.starts(with: folderComponents),
               documentComponents.count > folderComponents.count {
                workspace.activateFileViewerSelecting([
                    url.appendingPathComponent(documentComponents[folderComponents.count])
                ])
            } else {
                workspace.activateFileViewerSelecting([url])
            }
        }
        header.onPresentationModeChanged = { [weak self] mode in
            self?.setPresentationMode(mode, notifyIntegration: true)
        }
        header.onPrettifyChanged = { [weak self] enabled in
            self?.setPrettifyPreviewEnabled(enabled)
        }
        installSessionCallbacks()
        installJSONStructureCallbacks()
        observeSaveProgress()
        refreshChrome()
        if openingPresentation == .view {
            setPresentationMode(.view, notifyIntegration: false)
            if case let .table(row) = openingPosition, row > 0 {
                (installedPrimaryContentView as? CSVTableView)?.restoreVisibleRow(row)
                (installedPrimaryContentView as? ParquetTableView)?.restoreVisibleRow(row)
            }
        } else {
            header.presentationMode = .edit
            lastEditorViewport = editorView.viewportRange
            statusBar.updateByteWindow(lastEditorViewport, totalByteCount: session.byteCount)
            if openingPresentation == .prettified {
                waitingToPrettify = true
                openPrettifiedIfReady()
            }
        }
        openingPosition = nil
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        focusCurrentPresentation()
    }

    func refreshChrome() {
        guard let document else { return }
        let title = document.fileURL?.lastPathComponent
            ?? session.originalSourceURL.map { "\($0.lastPathComponent) — UTF-8 Copy" }
            ?? "Untitled"
        let isEdited = session.isEdited || document.isDocumentEdited
        header.update(
            fileURL: document.fileURL,
            title: title,
            typeName: session.syntaxFileType.displayName,
            typeAbbreviation: session.syntaxFileType.displayAbbreviation,
            byteCount: session.byteCount,
            edited: isEdited,
            structureAvailable: canToggleStructure
        )
        let textDocument = session.canAccessSource
        let viewLabel: String
        switch session.syntaxFileType {
        case .csv, .parquet: viewLabel = "Table"
        case .json, .xml, .yaml: viewLabel = "Tree"
        case .jsonLines: viewLabel = "Records"
        case .markdown: viewLabel = "Preview"
        default: viewLabel = "Read"
        }
        header.setPresentationLabels(view: viewLabel)
        let hasDistinctView = Self.prefersViewMode(for: session.syntaxFileType)
        header.setPresentationChoicesVisible(hasDistinctView)
        let canEditPresentation = !session.isReadOnly && !isPrettifyPreviewActive
            && (presentationMode == .edit || isCSVViewPresentation || !hasDistinctView)
        header.setPresentationEditable(
            canEditPresentation,
            reason: session.isUserReadOnly ? session.readOnlyError.localizedDescription : nil
        )
        statusBar.setDocumentState(edited: isEdited, readOnly: !canEditPresentation)
        navigationHost.setOutlineAvailable(Self.supportsStructure(for: session.syntaxFileType))
        if presentationMode == .edit {
            statusBar.updatePosition(line: currentLine, column: currentColumn, selectionByteCount: Int64(lastSelectionRange.count))
            statusBar.configureLineNavigation(currentLine: currentLine, totalLines: session.totalLineCount, enabled: textDocument)
        } else if session.syntaxFileType == .jsonLines {
            updateJSONRecordPosition()
        } else if session.syntaxFileType != .csv && session.syntaxFileType != .parquet {
            statusBar.configureLineNavigation(currentLine: nil, totalLines: nil, enabled: false)
            statusBar.setPositionSummary("\(session.syntaxFileType.displayName) \(viewLabel.lowercased())")
        }
        header.setEditingAvailable(
            textDocument,
            unavailableReason: session.readOnlyNotice
        )
        let findUnavailableReason: String? = isCSVInMemoryPresentation
            ? "Unload the in-memory CSV copy to use Find and Replace. Column filters remain available here."
            : session.hasUnresolvedSourceEncoding
                ? session.readOnlyNotice.map {
                    "\($0) Find remains available after reopening with an explicit encoding."
                }
                : session.readOnlyNotice
        header.setFindAvailable(
            textDocument && !isCSVInMemoryPresentation,
            unavailableReason: findUnavailableReason
        )
        header.setPrettifyAvailable(
            textDocument
                && presentationMode == .edit
                && (session.syntaxFileType == .json || session.syntaxFileType == .yaml)
        )
        header.setPrettifyOn(isPrettifyPreviewActive)
        refreshExportAvailability()
        view.window?.title = title
        view.window?.representedURL = document.fileURL
        view.window?.isDocumentEdited = isEdited
        if let notice = session.readOnlyNotice {
            statusBar.setState(
                notice,
                busy: session.isSourceEncodingValidationPending,
                isError: session.readOnlyNoticeIsError
            )
        }
    }

    func showStatus(_ text: String) {
        statusBar.setState(text, busy: false)
    }

    func showStatusError(_ text: String) {
        statusBar.setState(text, busy: false, isError: true)
    }

    func scrollToEndOfDocument() {
        let end = session.byteCount
        if presentationMode != .edit {
            setPresentationMode(.edit, notifyIntegration: true)
        }
        editorView.scrollTo(byteRange: end..<end)
    }

    func presentExternalChange(
        _ change: ExternalFileChange,
        onExportEdits: (() -> Void)? = nil,
        onReload: @escaping () -> Void,
        onKeep: @escaping () -> Void,
        onSaveAs: @escaping () -> Void
    ) {
        externalChangeBanner.onExportEdits = onExportEdits
        externalChangeBanner.onReload = onReload
        externalChangeBanner.onKeep = onKeep
        externalChangeBanner.onSaveAs = onSaveAs
        externalChangeBanner.present(change)
        externalBannerHeightConstraint.constant = 48
        view.needsLayout = true
        statusBar.setState("File changed on disk", busy: false, isError: true)
    }

    func dismissExternalChange() {
        externalChangeBanner.isHidden = true
        externalChangeBanner.onExportEdits = nil
        externalChangeBanner.onReload = nil
        externalChangeBanner.onKeep = nil
        externalChangeBanner.onSaveAs = nil
        externalBannerHeightConstraint.constant = 0
        view.needsLayout = true
    }

    @objc private func updateInterfaceDensity() {
        let density = LighTxtSettings.shared.density
        headerHeight.constant = density.headerHeight
        statusHeight.constant = density.statusHeight
    }

    private func configureLayout() {
        NotificationCenter.default.addObserver(
            self, selector: #selector(updateInterfaceDensity), name: .lighTxtDensityDidChange, object: nil
        )
        [header, findBar, externalChangeBanner, workspaceSplitView, statusBar].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview($0)
        }
        findHeightConstraint = findBar.heightAnchor.constraint(equalToConstant: 0)
        externalBannerHeightConstraint = externalChangeBanner.heightAnchor.constraint(equalToConstant: 0)

        editorView.translatesAutoresizingMaskIntoConstraints = false
        primaryContentHost.addSubview(editorView)
        installedPrimaryContentView = editorView
        NSLayoutConstraint.activate([
            editorView.leadingAnchor.constraint(equalTo: primaryContentHost.leadingAnchor),
            editorView.trailingAnchor.constraint(equalTo: primaryContentHost.trailingAnchor),
            editorView.topAnchor.constraint(equalTo: primaryContentHost.topAnchor),
            editorView.bottomAnchor.constraint(equalTo: primaryContentHost.bottomAnchor)
        ])

        workspaceSplitView.isVertical = true
        workspaceSplitView.dividerStyle = .thin
        workspaceSplitView.delegate = self
        workspaceSplitView.addArrangedSubview(primaryContentHost)
        workspaceSplitView.addArrangedSubview(navigationHost)
        navigationHost.isHidden = true

        let storedWidth = UserDefaults.standard.double(forKey: "LighTxt.StructureSidebarWidth")
        if storedWidth >= 260, storedWidth <= 560 {
            preferredStructureWidth = CGFloat(storedWidth)
        }

        NSLayoutConstraint.activate([
            header.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            header.topAnchor.constraint(equalTo: view.topAnchor),
            headerHeight,

            findBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            findBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            findBar.topAnchor.constraint(equalTo: header.bottomAnchor),
            findHeightConstraint,

            externalChangeBanner.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            externalChangeBanner.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            externalChangeBanner.topAnchor.constraint(equalTo: findBar.bottomAnchor),
            externalBannerHeightConstraint,

            statusBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            statusBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            statusBar.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            statusHeight,

            workspaceSplitView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            workspaceSplitView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            workspaceSplitView.topAnchor.constraint(equalTo: externalChangeBanner.bottomAnchor),
            workspaceSplitView.bottomAnchor.constraint(equalTo: statusBar.topAnchor)
        ])
        findBar.isHidden = true
        externalChangeBanner.isHidden = true
    }

    private func installSessionCallbacks() {
        session.callbacks.documentChanged = { [weak self] byteCount, edited in
            guard let self, let document = self.document else { return }
            self.documentDirtyStateDidChange?(edited)
            if self.isPrettifyPreviewActive {
                self.endPrettifyPreview(focusEditor: false)
            }
            if edited, !document.isDocumentEdited {
                document.updateChangeCount(.changeDone)
            } else if !edited, document.isDocumentEdited {
                document.updateChangeCount(.changeCleared)
            }
            let currentType = self.session.syntaxFileType
            let typeChanged = currentType != self.observedSyntaxFileType
            if typeChanged {
                self.handleSyntaxFileTypeChange(to: currentType)
            }
            self.refreshChrome()
            guard !typeChanged else { return }
            self.handleJSONDocumentChange()
            // A transactional rewrite publishes a temporary dirty state so
            // Close/Quit remains prompt-safe. Do not rebuild an unchanged CSV
            // table (or other rendered view) at that start notification; the
            // final notification installs exactly one fresh generation.
            guard !self.session.isBulkEditing else { return }
            if self.presentationMode == .view {
                (self.installedPrimaryContentView as? MarkdownPreviewView)?.reloadDocument()
                if let table = self.installedPrimaryContentView as? CSVTableView,
                   !table.consumeDocumentReloadSuppression() {
                    table.reloadDocument()
                }
            }
        }
        session.callbacks.editorViewportChanged = { [weak self] range, total in
            guard let self else { return }
            self.lastEditorViewport = range
            if self.presentationMode == .edit {
                self.statusBar.updateByteWindow(range, totalByteCount: total)
            }
            self.persistRecoveryMetadata()
        }
        session.callbacks.selectionChanged = { [weak self] range, line, column in
            self?.lastSelectionRange = range
            self?.currentLine = line
            self?.currentColumn = column
            if let self, self.presentationMode == .edit {
                self.statusBar.updatePosition(line: line, column: column, selectionByteCount: Int64(range.count))
                self.statusBar.configureLineNavigation(currentLine: line, totalLines: self.session.totalLineCount, enabled: self.session.canAccessSource)
            }
            self?.persistRecoveryMetadata()
        }
        session.callbacks.statusChanged = { [weak self] text, busy, isError in
            guard let self else { return }
            if !busy, let notice = self.session.readOnlyNotice {
                self.statusBar.setState(notice, busy: false, isError: true)
            } else {
                self.statusBar.setState(text, busy: busy, isError: isError)
            }
            if self.findBar.isHidden == false {
                self.findBar.setStatus(text, isError: isError)
            }
        }
        session.callbacks.accessStateChanged = { [weak self] in
            guard let self else { return }
            self.editorView.setTextEditable(!self.session.isReadOnly)
            if self.session.isReadOnly { self.pendingCSVReplaceCurrent = nil }
            self.findBar.presentation = self.findBarPresentation
            if !self.findBar.isHidden { self.findHeightConstraint.constant = self.findBar.preferredHeight }
            self.refreshChrome()
            (self.installedPrimaryContentView as? CSVTableView)?.refreshDocumentAccessState()
            self.openPrettifiedIfReady()
        }
        session.callbacks.matchChanged = { [weak self] match in
            guard let self else { return }
            if self.isCSVViewPresentation {
                if self.isReplacingCSVSearchMatch { return }
                self.isAdvancingAfterCSVReplace = false
                guard let match else {
                    self.csvTableView.focusSearchMatch(nil)
                    return
                }
                self.viewSearchOriginRange = match.byteRange
                self.csvTableView.focusSearchMatch(match.byteRange)
                if self.hasPublishedCSVFindAll {
                    if self.structureSearchResultsByRange[match.byteRange] != nil {
                        self.searchResultsSidebar.selectSearchResult(matching: match.byteRange)
                    } else {
                        self.revealCSVSearchMatch(match.byteRange)
                    }
                    return
                }
                self.revealCSVSearchMatch(match.byteRange)
                if self.isPublishingCSVFindAll {
                    self.preferredCSVSearchFocusRange = match.byteRange
                    self.skipNextCSVSidebarRevealRange = match.byteRange
                    return
                }
                self.csvTableView.updateSearchMatches(
                    [match.byteRange],
                    focusedRange: match.byteRange
                )
                self.preferredCSVSearchFocusRange = match.byteRange
                self.presentSearchResults(
                    [match],
                    total: 1,
                    truncated: false,
                    title: self.searchResultTitle(forFindAll: false),
                    selecting: nil
                )
                // This one-match state can occur when Return/Next flushes a
                // just-typed query. Follow it with the same automatic CSV
                // Find All used by the settled typing path.
                self.performAutomaticCSVSearch()
                return
            }
            guard let match else { return }
            guard self.presentationMode == .edit else {
                self.viewSearchOriginRange = match.byteRange
                if self.structureSearchResultsByRange[match.byteRange] != nil {
                    self.sidebarShowsSearchResults = true
                    self.searchResultsSidebar.selectSearchResult(matching: match.byteRange)
                    return
                }
                self.presentSearchResults(
                    [match],
                    total: 1,
                    truncated: false,
                    title: self.searchResultTitle(forFindAll: false),
                    selecting: match.byteRange
                )
                return
            }
            self.editorView.scrollTo(byteRange: match.byteRange)
        }
        session.callbacks.findAllCompleted = { [weak self] summary in
            guard let self else { return }
            let selectedRange: Range<Int64>?
            if self.isCSVViewPresentation {
                let preferredRange = self.preferredCSVSearchFocusRange
                    ?? self.session.currentMatch?.byteRange
                let focusedMatch = preferredRange.flatMap { preferred in
                    summary.retainedMatches.first { $0.byteRange == preferred }
                }
                selectedRange = focusedMatch?.byteRange
                self.isAdvancingAfterCSVReplace = false
                self.hasPublishedCSVFindAll = false
                self.isPublishingCSVFindAll = true
                self.preferredCSVSearchFocusRange = selectedRange
                // The active row is projection-aware and therefore cannot be
                // chosen until byte offsets have been mapped off-main. Never
                // expose a provisional raw-first match to Replace Current.
                self.session.focusSearchMatch(nil)
                self.viewSearchOriginRange = selectedRange
                self.csvTableView.updateSearchMatches(
                    summary.retainedMatches.map(\.byteRange),
                    focusedRange: selectedRange
                )
            } else {
                selectedRange = nil
            }
            self.presentSearchResults(
                summary.retainedMatches,
                total: summary.totalMatches,
                truncated: summary.retainedLimitReached,
                totalIsExact: summary.isComplete,
                title: self.searchResultTitle(forFindAll: true),
                selecting: selectedRange,
                selectFirstVisibleCSVMatch: self.isCSVViewPresentation,
                onPresented: self.isCSVViewPresentation ? { [weak self] resolvedRange in
                    guard let self, self.isCSVViewPresentation else { return }
                    self.isPublishingCSVFindAll = false
                    self.hasPublishedCSVFindAll = true
                    let range = resolvedRange
                    self.preferredCSVSearchFocusRange = nil
                    self.viewSearchOriginRange = range
                    self.csvTableView.focusSearchMatch(range)
                    if let range,
                       let result = self.structureSearchResultsByRange[range] {
                        self.session.focusSearchMatch(result.match)
                    } else {
                        self.session.focusSearchMatch(nil)
                    }
                    if let replacement = self.pendingCSVReplaceCurrent {
                        self.pendingCSVReplaceCurrent = nil
                        if range != nil {
                            DispatchQueue.main.async { [weak self] in
                                guard let self, self.isCSVViewPresentation else { return }
                                self.findBarReplaceCurrent(self.findBar, replacement: replacement)
                            }
                        } else if summary.retainedMatches.isEmpty {
                            self.findBar.setStatus("No matches")
                        } else {
                            self.findBar.setStatus("No matching data row is visible")
                        }
                    }
                } : nil
            )
            if summary.isComplete {
                let noun = summary.totalMatches == 1 ? "match" : "matches"
                self.findBar.setStatus("\(summary.totalMatches.formatted()) \(noun)")
            } else {
                self.findBar.setStatus(
                    "Showing first \(summary.totalMatches.formatted()) matches  ·  Find All to count"
                )
            }
        }
        session.callbacks.searchResultsInvalidated = { [weak self] in
            guard let self else { return }
            self.searchPreviewGeneration &+= 1
            self.searchPreviewCancellation?.cancel()
            self.searchPreviewCancellation = nil
            self.viewSearchOriginRange = nil
            self.hasPublishedCSVFindAll = false
            self.isPublishingCSVFindAll = false
            self.pendingCSVReplaceCurrent = nil
            self.isAdvancingAfterCSVReplace = false
            self.preferredCSVSearchFocusRange = nil
            self.skipNextCSVSidebarRevealRange = nil
            (self.installedPrimaryContentView as? CSVTableView)?.clearSearchMatches()
            self.structureSearchResultsByRange.removeAll(keepingCapacity: true)
            self.navigationHost.clearResults()
            self.focusedStructureSearchRange = nil
            guard self.sidebarShowsSearchResults else { return }
            self.sidebarShowsSearchResults = false
            if self.isCSVViewPresentation {
                self.setStructureVisible(false)
                return
            }
            if self.presentationMode == .view, self.session.syntaxFileType.hasJSONTree {
                self.restoreJSONStructureAfterSearch()
                return
            }
            if !Self.supportsStructure(for: self.session.syntaxFileType) {
                self.setStructureVisible(false)
            }
        }
        session.callbacks.structureChanged = { [weak self] folds, data, base, type in
            guard let self else { return }
            guard !(self.presentationMode == .view && type.hasJSONTree) else { return }
            if type.hasJSONTree { self.jsonPresentedGeneration = nil }
            self.structureSidebar.update(
                folds: folds,
                viewportData: data,
                viewportBaseOffset: base,
                fileType: type
            )
        }
        session.callbacks.error = { [weak self] error in
            guard let self else { return }
            if self.documentErrorHandler?(error) == true { return }
            self.statusBar.setState(error.localizedDescription, busy: false, isError: true)
            if let window = self.view.window {
                window.presentError(error)
            } else {
                NSApp.presentError(error)
            }
        }
    }

    private func searchResultTitle(forFindAll: Bool) -> String {
        if forFindAll { return "Find Results" }
        switch session.syntaxFileType {
        case .json: return "JSON Explorer"
        case .jsonLines: return "JSON Lines"
        case .yaml: return "YAML Explorer"
        case .xml: return "XML Explorer"
        default: return "Find Results"
        }
    }

    private func performAutomaticCSVSearch() {
        if session.byteCount > Self.largeCSVSearchThreshold {
            session.findAll(
                retainedLimit: Self.largeCSVInteractiveMatchLimit,
                scanMatchLimit: Self.largeCSVInteractiveMatchLimit
            )
        } else {
            session.findAll()
        }
    }

    private func presentSearchResults(
        _ matches: [SearchMatch],
        total: Int,
        truncated: Bool,
        totalIsExact: Bool = true,
        title: String,
        selecting selectedRange: Range<Int64>?,
        selectFirstVisibleCSVMatch: Bool = false,
        onPresented: ((Range<Int64>?) -> Void)? = nil
    ) {
        if isCSVViewPresentation,
           !csvTableView.isSearchNavigationProjectionSettled {
            // A sort/filter transition still owns the row projection. Wait
            // without scanning the old map repeatedly, then resolve against
            // the projection that actually reaches the table.
            searchPreviewGeneration &+= 1
            searchPreviewCancellation?.cancel()
            searchPreviewCancellation = nil
            let retryGeneration = searchPreviewGeneration
            let retryQuery = session.searchQuery
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(80)) { [weak self] in
                guard let self,
                      self.searchPreviewGeneration == retryGeneration,
                      self.session.searchQuery == retryQuery,
                      self.isCSVViewPresentation else { return }
                self.presentSearchResults(
                    matches,
                    total: total,
                    truncated: truncated,
                    totalIsExact: totalIsExact,
                    title: title,
                    selecting: self.preferredCSVSearchFocusRange ?? selectedRange,
                    selectFirstVisibleCSVMatch: selectFirstVisibleCSVMatch,
                    onPresented: onPresented
                )
            }
            return
        }
        searchPreviewGeneration &+= 1
        searchPreviewCancellation?.cancel()
        let cancellation = CancellationToken()
        searchPreviewCancellation = cancellation
        let generation = searchPreviewGeneration
        let query = session.searchQuery
        let wasViewing = presentationMode == .view
        let csvNavigationContext = isCSVViewPresentation
            ? csvTableView.makeSearchNavigationContext()
            : nil
        let snapshot: DocumentSnapshot
        do {
            snapshot = try session.engine.snapshot()
        } catch {
            session.callbacks.error?(error)
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let navigationResolution = try? csvNavigationContext?.resolve(
                ranges: matches.map(\.byteRange),
                cancellation: cancellation
            )
            let csvRecords = navigationResolution.map { resolution in
                matches.map { resolution.sourceRecordsByRange[$0.byteRange] }
            }
            let resolvedSelectedRange: Range<Int64>?
            if selectFirstVisibleCSVMatch, let navigationResolution {
                func displayedRow(for range: Range<Int64>) -> Int64? {
                    guard let record = navigationResolution.sourceRecordsByRange[range] else {
                        return nil
                    }
                    return navigationResolution.displayedRowsByRecord[record]
                }
                if let selectedRange, displayedRow(for: selectedRange) != nil {
                    resolvedSelectedRange = selectedRange
                } else {
                    resolvedSelectedRange = matches.enumerated().compactMap { index, match in
                        displayedRow(for: match.byteRange).map {
                            (range: match.byteRange, displayedRow: $0, index: index)
                        }
                    }.min { lhs, rhs in
                        if lhs.displayedRow != rhs.displayedRow {
                            return lhs.displayedRow < rhs.displayedRow
                        }
                        return lhs.index < rhs.index
                    }?.range
                }
            } else {
                resolvedSelectedRange = selectedRange
            }
            let results = StructureSearchResultBuilder.build(
                snapshot: snapshot,
                matches: matches,
                csvRecords: csvRecords,
                csvFirstRowIsHeader: csvNavigationContext?.firstRowIsHeader == true,
                cancellation: cancellation
            )
            DispatchQueue.main.async {
                guard let self,
                      !cancellation.isCancelled,
                      self.searchPreviewGeneration == generation,
                      self.session.searchQuery == query,
                      self.presentationMode == (wasViewing ? .view : .edit) else { return }
                self.searchPreviewCancellation = nil
#if LIGHTXT_RUNTIME_QA
                self.runtimeQAResultPublicationCount += 1
#endif
                let csvProjectionChanged: Bool
                if let csvNavigationContext, let navigationResolution {
                    csvProjectionChanged = !self.csvTableView.installSearchNavigation(
                        navigationResolution,
                        from: csvNavigationContext
                    )
                } else if let csvNavigationContext {
                    csvProjectionChanged = !self.csvTableView.isSearchNavigationContextCurrent(
                        csvNavigationContext
                    )
                } else {
                    csvProjectionChanged = false
                }
                if csvProjectionChanged {
                    // A filter, sort, reload, or edit changed the projection
                    // while row mapping ran. Resolve again against the current
                    // table instead of selecting from the stale projection.
                    self.presentSearchResults(
                        matches,
                        total: total,
                        truncated: truncated,
                        totalIsExact: totalIsExact,
                        title: title,
                        selecting: self.preferredCSVSearchFocusRange ?? selectedRange,
                        selectFirstVisibleCSVMatch: selectFirstVisibleCSVMatch,
                        onPresented: onPresented
                    )
                    return
                }
                var presentedSelectedRange = resolvedSelectedRange
                if selectFirstVisibleCSVMatch,
                   let navigationResolution,
                   let latestPreferred = self.preferredCSVSearchFocusRange,
                   let preferredRecord = navigationResolution.sourceRecordsByRange[latestPreferred],
                   navigationResolution.displayedRowsByRecord[preferredRecord] != nil {
                    // Find Next may complete while the result previews are
                    // still being built. Preserve that newer user intent
                    // instead of snapping back to the earlier initial row.
                    presentedSelectedRange = latestPreferred
                }
                self.navigationHost.setResultCount(total, exact: totalIsExact)
                self.sidebarShowsSearchResults = true
                self.structureSearchResultsByRange = Dictionary(
                    uniqueKeysWithValues: results.map { ($0.match.byteRange, $0) }
                )
                self.focusedStructureSearchRange = nil
                if self.isStructuredViewPresentation,
                   self.installedPrimaryContentView === self.searchContextSidebar {
                    self.showStructureFullWorkspace()
                }
                self.searchResultsSidebar.updateSearchResults(
                    results,
                    total: total,
                    truncated: truncated,
                    totalIsExact: totalIsExact,
                    title: title
                )
                self.setStructureVisible(true)
                if let presentedSelectedRange {
                    self.searchResultsSidebar.selectSearchResult(matching: presentedSelectedRange)
                }
                // A direct reveal used while this preview was being built is
                // now represented by the sidebar selection (or proved hidden).
                self.skipNextCSVSidebarRevealRange = nil
                onPresented?(presentedSelectedRange)
            }
        }
    }

    private func revealJSONSearchResult(_ result: StructureSearchResult) {
        guard presentationMode == .view,
              session.syntaxFileType.hasJSONTree,
              let index = jsonStructureController.index,
              index.isOpen else { return }
        searchPreviewGeneration &+= 1
        searchPreviewCancellation?.cancel()
        let cancellation = CancellationToken()
        searchPreviewCancellation = cancellation
        let generation = searchPreviewGeneration
        let query = session.searchQuery

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let payload: Result<(JSONStructureAncestry, [JSONStructureNodePreview?]), Error>
            do {
                let ancestry = try index.containerAncestry(
                    containing: result.match.byteRange,
                    maximumRecordReads: 4_096,
                    cancellation: cancellation
                )
                if cancellation.isCancelled { throw CancellationError() }
                let previews = ancestry.nodes.map { node -> JSONStructureNodePreview? in
                    if cancellation.isCancelled { return nil }
                    return try? index.preview(for: node)
                }
                payload = .success((ancestry, previews))
            } catch {
                payload = .failure(error)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self,
                      !cancellation.isCancelled,
                      self.searchPreviewGeneration == generation,
                      self.session.searchQuery == query,
                      self.presentationMode == .view,
                      self.session.syntaxFileType.hasJSONTree,
                      self.jsonStructureController.index === index,
                      index.isOpen else { return }
                self.searchPreviewCancellation = nil
                switch payload {
                case .failure(is CancellationError):
                    break
                case .failure(let error):
                    self.statusBar.setState(
                        "Could not reveal JSON match: \(error.localizedDescription)",
                        busy: false,
                        isError: true
                    )
                case let .success((ancestry, previews)):
                    self.presentFocusedJSONSearchResult(
                        result,
                        ancestry: ancestry,
                        previews: previews,
                        index: index
                    )
                }
            }
        }
    }

    private func revealCSVSearchMatch(_ range: Range<Int64>) {
        csvTableView.revealSearchMatch(range) { [weak self] location in
            guard let self, self.isCSVViewPresentation, let location else { return }
            if location.isHeader {
                self.statusBar.setState("Match is in the CSV header", busy: false)
            } else if location.displayedRow == nil {
                self.statusBar.setState(
                    "CSV row \(location.sourceRowNumber.formatted()) is hidden by the current filters",
                    busy: false
                )
            } else {
                self.statusBar.setState(
                    "Viewing CSV row \(location.sourceRowNumber.formatted())",
                    busy: false
                )
            }
        }
    }

    private func presentFocusedJSONSearchResult(
        _ result: StructureSearchResult,
        ancestry: JSONStructureAncestry,
        previews: [JSONStructureNodePreview?],
        index: JSONStructureIndex
    ) {
        guard sidebarShowsSearchResults,
              jsonStructureController.index === index,
              index.isOpen else { return }
        let matchIdentifier = "json-search-focus:\(result.match.byteRange.lowerBound):\(result.match.byteRange.upperBound)"
        var descendant = StructureSidebarNode(
            identifier: matchIdentifier,
            title: result.text,
            subtitle: "Exact source match  ·  byte \(result.match.byteRange.lowerBound.formatted())  ·  \(result.match.byteRange.count.formatted()) bytes",
            range: result.match.byteRange,
            kind: nil,
            highlightUTF16Range: result.highlightUTF16Range,
            isSearchMatch: true
        )

        func wrappingNode(
            at offset: Int,
            around child: StructureSidebarNode
        ) -> StructureSidebarNode {
            let node = ancestry.nodes[offset]
            let preview = offset < previews.count ? previews[offset] : nil
            let identifier = jsonSidebarIdentifier(for: node, index: index)
            let title: String
            switch node.kind {
            case .document:
                title = "JSON document"
            case .object where node.depth == 0:
                title = "Root object"
            case .array where node.depth == 0:
                title = "Root array"
            case .object:
                title = preview?.key ?? "Object at byte \(node.byteRange.lowerBound.formatted())"
            case .array:
                title = preview?.key ?? "Array at byte \(node.byteRange.lowerBound.formatted())"
            case .string, .number, .boolean, .null, .invalid:
                title = preview?.key ?? "Value at byte \(node.byteRange.lowerBound.formatted())"
            }
            let sidebarNode = StructureSidebarNode(
                identifier: identifier,
                title: title,
                subtitle: jsonSubtitle(for: node, preview: preview),
                valueText: jsonValueText(for: node, preview: preview),
                valueType: jsonTypeLabel(for: node),
                webLinks: jsonWebLinks(for: preview),
                range: node.byteRange,
                kind: syntaxFoldKind(for: node.kind),
                children: [child],
                childState: .loaded
            )
            return sidebarNode
        }

        // The index returns the synthetic document first, followed by a
        // consecutive proven container suffix. Build the known suffix around
        // the match before inserting an ellipsis at any depth discontinuity;
        // placing it below the deepest node would imply a false hierarchy.
        if ancestry.nodes.count > 1 {
            for offset in ancestry.nodes.indices.dropFirst().reversed() {
                descendant = wrappingNode(at: offset, around: descendant)
            }
        }
        if !ancestry.isComplete {
            let ellipsis = StructureSidebarNode(
                identifier: "json-search-focus:bounded:\(result.match.byteRange.lowerBound)",
                title: "… bounded ancestry",
                subtitle: "Some wide sibling groups were skipped after \(ancestry.recordReadCount.formatted()) index reads",
                range: result.match.byteRange,
                kind: nil,
                children: [descendant],
                childState: .loaded
            )
            descendant = ellipsis
        }
        if !ancestry.nodes.isEmpty {
            descendant = wrappingNode(at: 0, around: descendant)
        }

        focusedStructureSearchRange = result.match.byteRange
        searchContextSidebar.presentation = .fullWorkspace
        installPrimaryContentView(searchContextSidebar)
        primaryContentHost.isHidden = false
        setStructureVisible(true)
        searchContextSidebar.applyTreeSnapshot(
            [descendant],
            title: "JSON Explorer",
            scope: ancestry.isComplete
                ? "Exact match path  ·  byte \(result.match.byteRange.lowerBound.formatted())"
                : "Bounded match path  ·  byte \(result.match.byteRange.lowerBound.formatted())",
            documentByteCount: index.sourceByteCount,
            preservingExpansion: false
        )
        searchContextSidebar.revealNode(withIdentifier: matchIdentifier)
        statusBar.setState(
            "Viewing JSON match at byte \(result.match.byteRange.lowerBound.formatted())",
            busy: false
        )
    }

    private func installJSONStructureCallbacks() {
        jsonStructureController.callbacks.progress = { [weak self] progress in
            self?.showJSONProgress(progress)
        }
        jsonStructureController.callbacks.ready = { [weak self] index in
            guard let self else { return }
            self.jsonKnownRevision = index.sourceRevision
            guard self.presentationMode == .view,
                  self.session.syntaxFileType.hasJSONTree else { return }
            self.presentJSONIndex(index)
        }
        jsonStructureController.callbacks.invalidated = { [weak self] in
            guard let self else { return }
            self.resetJSONSidebarState()
            guard self.presentationMode == .view,
                  self.session.syntaxFileType.hasJSONTree else { return }
            self.structureSidebar.showLoading(
                StructureSidebarLoadingState(
                    title: "Refreshing JSON",
                    detail: "The document changed. Rebuilding its file-backed outline…",
                    totalByteCount: self.session.byteCount
                )
            )
        }
        jsonStructureController.callbacks.error = { [weak self] error in
            guard let self,
                  self.presentationMode == .view,
                  self.session.syntaxFileType.hasJSONTree else { return }
            self.structureSidebar.showMessage(
                title: "JSON outline unavailable",
                detail: error.localizedDescription,
                scope: "The editor remains available"
            )
            self.statusBar.setState(error.localizedDescription, busy: false, isError: true)
        }
    }

    private static func prefersViewMode(for fileType: SyntaxFileType) -> Bool {
        fileType.hasJSONTree || fileType == .markdown || fileType == .csv || fileType == .parquet
    }

    private static func supportsStructure(for fileType: SyntaxFileType) -> Bool {
        fileType.hasJSONTree || fileType == .xml || fileType == .yaml
    }

    var canToggleStructure: Bool {
        Self.supportsStructure(for: session.syntaxFileType)
    }

    /// Save As may change the detected format without replacing this window
    /// controller. Release the old renderer's captured snapshots/indexes and
    /// reinstall the presentation for the new format immediately.
    private func handleSyntaxFileTypeChange(to newType: SyntaxFileType) {
        endPrettifyPreview(focusEditor: false)
        isCSVInMemoryMode = false
        observedSyntaxFileType = newType
        syntaxChangedDuringSave = true
        jsonRebuildWork?.cancel()
        jsonRebuildWork = nil
        jsonStructureController.reset()
        jsonKnownRevision = nil
        resetJSONSidebarState()
        sidebarShowsSearchResults = false
        structureSearchResultsByRange.removeAll(keepingCapacity: true)
        navigationHost.clearResults()
        focusedStructureSearchRange = nil
        if !Self.supportsStructure(for: newType) {
            editModeStructureWasVisible = false
            setStructureVisible(false)
        }
        // JSON View hides the primary pane instead of installing a replacement
        // view. Normalize through the editor first so an old CSV/Markdown
        // renderer cannot keep scanning or retain its source invisibly.
        restoreEditorAsPrimaryContent()

        if newType == .parquet {
            // Parquet has no editable text presentation. Force the actual
            // table installation as well as the header selection, including
            // defensive format transitions initiated by document navigation.
            presentationMode = .edit
            findBar.query = ""
            if !findBar.isHidden { findBarDidRequestClose(findBar) }
            setPresentationMode(.view, notifyIntegration: true)
            return
        }

        if presentationMode == .view, Self.prefersViewMode(for: newType) {
            // Force the existing logical mode back through its installation
            // path so JSON, Markdown, and CSV cannot leave stale UI behind.
            presentationMode = .edit
            setPresentationMode(.view, notifyIntegration: true)
        } else if presentationMode == .view {
            setPresentationMode(.edit, notifyIntegration: true)
        } else {
            restoreEditorAsPrimaryContent()
            editorView.reloadPreservingSelection()
            header.presentationMode = .edit
        }
    }

    func focusCurrentPresentation() {
        guard let window = view.window else { return }
        switch presentationMode {
        case .edit:
            window.makeFirstResponder(isPrettifyPreviewActive ? prettifiedViewportView : editorView)
        case .view:
            if session.syntaxFileType == .markdown {
                window.makeFirstResponder(markdownPreviewView)
            } else if session.syntaxFileType == .csv {
                if isCSVInMemoryMode {
                    parquetTableView.focusTable()
                } else {
                    window.makeFirstResponder(csvTableView)
                }
            } else if session.syntaxFileType == .parquet {
                parquetTableView.focusTable()
            } else {
                window.makeFirstResponder(sidebarShowsSearchResults ? searchResultsSidebar : structureSidebar)
            }
        }
    }

    private func handleJSONDocumentChange() {
        guard session.syntaxFileType.hasJSONTree else { return }
        let snapshot: DocumentSnapshot
        do {
            snapshot = try session.editorSnapshot()
        } catch {
            if presentationMode == .view {
                structureSidebar.showMessage(
                    title: "JSON outline unavailable",
                    detail: error.localizedDescription,
                    scope: "The editor remains available"
                )
            }
            return
        }

        if session.isBulkEditing {
            jsonKnownRevision = nil
            jsonRebuildWork?.cancel()
            // The replacement has not published its final revision yet, but
            // the visible outline must stop claiming it is current now.
            jsonStructureController.invalidate(forRevision: snapshot.revision &+ 1)
            return
        }

        guard jsonKnownRevision != snapshot.revision else { return }
        jsonKnownRevision = snapshot.revision
        jsonStructureController.invalidate(forRevision: snapshot.revision)
        scheduleJSONRebuildIfViewing()
    }

    private func scheduleJSONRebuildIfViewing() {
        jsonRebuildWork?.cancel()
        guard presentationMode == .view,
              session.syntaxFileType.hasJSONTree,
              !session.isBulkEditing else { return }
        let work = DispatchWorkItem { [weak self] in self?.startJSONStructureIfNeeded() }
        jsonRebuildWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.30, execute: work)
    }

    private func startJSONStructureIfNeeded() {
        guard presentationMode == .view,
              session.syntaxFileType.hasJSONTree,
              !session.isBulkEditing else { return }
        do {
            let snapshot = try session.editorSnapshot()
            if let knownRevision = jsonKnownRevision, knownRevision != snapshot.revision {
                jsonStructureController.invalidate(forRevision: snapshot.revision)
            }
            jsonKnownRevision = snapshot.revision
            if let index = jsonStructureController.index,
               index.sourceRevision == snapshot.revision,
               index.isJSONLines == (session.syntaxFileType == .jsonLines),
               index.isOpen {
                if jsonPresentedGeneration != index.generation {
                    presentJSONIndex(index)
                } else {
                    updateJSONReadyStatus(index)
                }
                return
            }
            if jsonStructureController.isBuilding {
                if let progress = jsonStructureController.latestProgress {
                    showJSONProgress(progress)
                }
                return
            }
            resetJSONSidebarState()
            var configuration = JSONStructureIndexConfiguration.default
            configuration.isJSONLines = session.syntaxFileType == .jsonLines
            jsonStructureController.rebuild(snapshot: snapshot, configuration: configuration)
        } catch {
            structureSidebar.showMessage(
                title: "JSON outline unavailable",
                detail: error.localizedDescription,
                scope: "The editor remains available"
            )
            statusBar.setState(error.localizedDescription, busy: false, isError: true)
        }
    }

    private func showJSONProgress(_ progress: JSONStructureIndexProgress) {
        guard presentationMode == .view,
              session.syntaxFileType.hasJSONTree else { return }
        structureSidebar.showLoading(
            StructureSidebarLoadingState(
                title: "Mapping JSON",
                detail: "Mapping the entire document into a searchable outline. You can return to Source at any time.",
                fractionCompleted: progress.fractionCompleted,
                processedByteCount: progress.processedBytes,
                totalByteCount: progress.totalBytes
            )
        )
        let percent = Int(progress.fractionCompleted * 100)
        statusBar.setState(
            "Mapping JSON \(percent)%  ·  \(progress.parsedValueCount.formatted()) values  ·  \(progress.indexedContainerCount.formatted()) groups",
            busy: true
        )
        statusBar.showFileBackedView(totalByteCount: progress.totalBytes)
    }

    private func presentJSONIndex(_ index: JSONStructureIndex, startingAtRecord requestedRecord: Int64? = nil) {
        guard jsonStructureController.index === index, index.isOpen else { return }
        let isFirstVisiblePresentation = jsonPresentedGeneration != index.generation
        resetJSONSidebarState()
        jsonPresentedGeneration = index.generation
        let root = index.documentRoot
        let identifier = jsonSidebarIdentifier(for: root, index: index)
        jsonNodeBySidebarIdentifier[identifier] = root
        jsonRootSidebarIdentifier = identifier
        if index.isJSONLines {
            if requestedRecord != nil { pendingTreeAnchor = nil }
            let savedRecord = pendingTreeAnchor?.record.flatMap { record in
                index.recordCursor(forOneBasedRecord: record) == nil ? nil : record
            }
            firstDisplayedJSONRecord = requestedRecord ?? savedRecord ?? 1
            revealFirstJSONRecordAfterJump = requestedRecord != nil
            jsonCursorByParentIdentifier[identifier] = index.recordCursor(forOneBasedRecord: firstDisplayedJSONRecord)
            updateJSONRecordPosition()
        }
        let issueText = index.diagnosticCount > 0
            ? "  ·  \(index.diagnosticCount.formatted()) syntax issue\(index.diagnosticCount == 1 ? "" : "s")"
            : ""
        let rootNode = StructureSidebarNode(
            identifier: identifier,
            title: index.isJSONLines ? "JSON Lines records" : "JSON document",
            subtitle: "\(index.parsedValueCount.formatted()) values  ·  \(index.indexedContainerCount.formatted()) groups\(issueText)",
            range: root.byteRange,
            kind: .object,
            childState: (root.childCount ?? 0) > 0 ? .unloaded : .leaf
        )
        structureSidebar.applyTreeSnapshot(
            [rootNode],
            title: index.isJSONLines ? "JSON Lines" : "JSON Explorer",
            scope: jsonIndexScope(index),
            documentByteCount: index.sourceByteCount,
            preservingExpansion: false
        )
        updateJSONReadyStatus(index)
        if isFirstVisiblePresentation {
            LighTxtSignpost.event("JSONVisibleReady", bytes: index.sourceByteCount)
        }
    }

    private func updateJSONRecordPosition() {
        let total = jsonStructureController.index?.documentRoot.childCount
        statusBar.configureRecordNavigation(current: firstDisplayedJSONRecord, total: total)
        if let total, total > 0 {
            statusBar.setPositionSummary("Record \(firstDisplayedJSONRecord.formatted()) of \(total.formatted())")
        } else {
            statusBar.setPositionSummary(total == nil ? "Indexing records" : "0 records")
        }
    }

    private func updateJSONReadyStatus(_ index: JSONStructureIndex) {
        let readyText: String
        if index.diagnosticCount > 0 {
            readyText = "JSON mapped with \(index.diagnosticCount.formatted()) syntax issue\(index.diagnosticCount == 1 ? "" : "s")"
        } else {
            readyText = "JSON mapped  ·  \(index.parsedValueCount.formatted()) values"
        }
        statusBar.setState(readyText, busy: false, isError: index.diagnosticCount > 0)
        statusBar.showFileBackedView(totalByteCount: index.sourceByteCount)
    }

    private func restoreJSONStructureAfterSearch() {
        guard presentationMode == .view, session.syntaxFileType.hasJSONTree else { return }
        showStructureFullWorkspace()
        if let index = jsonStructureController.index, index.isOpen {
            if jsonPresentedGeneration != index.generation { presentJSONIndex(index) }
        } else if let progress = jsonStructureController.latestProgress,
                  jsonStructureController.isBuilding {
            showJSONProgress(progress)
        } else {
            startJSONStructureIfNeeded()
        }
    }

    private func resetJSONSidebarState() {
        (view.window?.attachedSheet as? JSONArrayTablePanel)?.dismiss()
        jsonSidebarRequestGeneration &+= 1
        revealFirstJSONRecordAfterJump = false
        jsonStructureController.cancelPageRequests()
        jsonNodeBySidebarIdentifier.removeAll(keepingCapacity: true)
        jsonParentIdentifierBySidebarIdentifier.removeAll(keepingCapacity: true)
        jsonPathComponentBySidebarIdentifier.removeAll(keepingCapacity: true)
        jsonRootSidebarIdentifier = nil
        jsonCursorByParentIdentifier.removeAll(keepingCapacity: true)
        jsonLoadingParents.removeAll(keepingCapacity: true)
        jsonLoadMoreParentByIdentifier.removeAll(keepingCapacity: true)
        jsonPresentedGeneration = nil
    }

    private func jsonIndexScope(_ index: JSONStructureIndex) -> String {
        var components = [
            ByteCountFormatter.lighTxt.string(fromByteCount: index.sourceByteCount),
            "\(index.parsedValueCount.formatted()) values",
        ]
        if index.diagnosticCount > 0 {
            components.append("\(index.diagnosticCount.formatted()) issues")
        }
        return components.joined(separator: "  ·  ")
    }

    private func observeSaveProgress() {
        saveObserver = NotificationCenter.default.addObserver(
            forName: .lighTxtSaveProgress,
            object: document,
            queue: .main
        ) { [weak self] notification in
            let fraction = notification.userInfo?["progress"] as? Double ?? 0
            let sourceRebased = notification.userInfo?["sourceRebased"] as? Bool ?? false
            let failureDescription = notification.userInfo?["failureDescription"] as? String
            Task { @MainActor [weak self] in
                if let failureDescription {
                    self?.statusBar.setState(failureDescription, busy: false, isError: true)
                } else if fraction < 1 {
                    self?.statusBar.setState("Saving \(Int(fraction * 100))%", busy: true)
                } else {
                    guard let self else { return }
                    self.statusBar.setState("Saved", busy: false)
                    self.refreshChrome()
                    if self.syntaxChangedDuringSave {
                        // The type-transition path already installed a fresh
                        // renderer/index against the post-save source.
                        self.syntaxChangedDuringSave = false
                    } else if sourceRebased, self.session.syntaxFileType.hasJSONTree {
                        // Atomic save rebases the source inode without always
                        // changing the edit revision. Drop the old snapshot so
                        // the replaced source and disk index are reclaimed.
                        self.jsonRebuildWork?.cancel()
                        self.jsonRebuildWork = nil
                        self.jsonStructureController.reset()
                        self.jsonKnownRevision = nil
                        self.resetJSONSidebarState()
                        if self.presentationMode == .view {
                            self.startJSONStructureIfNeeded()
                        }
                    }
                }
            }
        }
    }

    @objc func showFindPanel(_ sender: Any?) {
        let selection = LighTxtSettings.shared.search.useSelection && presentationMode == .edit && !isPrettifyPreviewActive
            ? editorView.useSelectionForFind() : nil
        presentFindPanel(selection: selection, escapeSelection: true)
    }

    private func presentFindPanel(selection: String?, escapeSelection: Bool = false) {
        if isPrettifyPreviewActive { endPrettifyPreview(focusEditor: false) }
        guard !isCSVInMemoryPresentation else {
            NSSound.beep()
            statusBar.setState(
                "Use File-Backed View to Find or Replace CSV text.",
                busy: false
            )
            return
        }
        guard session.canAccessSource else {
            NSSound.beep()
            parquetTableView.focusTable()
            return
        }
        if findBar.isHidden { findBar.applyInitialOptions() }
        findBar.presentation = findBarPresentation
        findBar.isHidden = false
        findHeightConstraint.constant = findBar.preferredHeight
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.14
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            view.layoutSubtreeIfNeeded()
        }
        if let selection, !selection.isEmpty {
            findBar.query = escapeSelection && findBar.usesRegularExpression
                ? NSRegularExpression.escapedPattern(for: selection) : selection
        } else if isCSVViewPresentation, !findBar.query.isEmpty {
            performAutomaticCSVSearch()
        } else {
            updateSourceHighlights()
        }
        findBar.focus(selectAll: selection != nil)
    }

    @objc func findNext(_ sender: Any?) {
        if isPrettifyPreviewActive { endPrettifyPreview(focusEditor: false) }
        guard session.canAccessSource, !isCSVInMemoryPresentation else { return }
        if !findBar.isHidden { findBar.flushPendingQueryChange() }
        findBarFindNext(findBar, backwards: false)
    }

    @objc func findPrevious(_ sender: Any?) {
        if isPrettifyPreviewActive { endPrettifyPreview(focusEditor: false) }
        guard session.canAccessSource, !isCSVInMemoryPresentation else { return }
        if !findBar.isHidden { findBar.flushPendingQueryChange() }
        findBarFindNext(findBar, backwards: true)
    }

    @objc func useSelectionForFind(_ sender: Any?) {
        if isPrettifyPreviewActive { endPrettifyPreview(focusEditor: false) }
        guard session.canAccessSource, !isCSVInMemoryPresentation else { return }
        guard let selected = editorView.useSelectionForFind(), !selected.isEmpty else { return }
        presentFindPanel(selection: selected)
    }

    @objc func showGoToLine(_ sender: Any?) {
        statusBar.showGoToLine()
    }

    var canNavigatePosition: Bool { statusBar.canNavigatePosition }
    var positionNavigationTitle: String {
        if presentationMode == .view, session.syntaxFileType == .jsonLines { return "Go to Record…" }
        return presentationMode == .view && (session.syntaxFileType == .csv || session.syntaxFileType == .parquet)
            ? "Go to Row…" : "Go to Line…"
    }

    @objc func toggleStructure(_ sender: Any?) {
        if isPrettifyPreviewActive { endPrettifyPreview(focusEditor: false) }
        guard canToggleStructure else { return }
        if presentationMode == .view {
            selectNavigationTab(results: false)
            return
        }
        setStructureVisible(!structureIsVisible)
    }

    private func selectNavigationTab(results: Bool) {
        sidebarShowsSearchResults = results
        if isStructuredViewPresentation {
            if results, focusedStructureSearchRange != nil,
               installedPrimaryContentView === searchContextSidebar {
                primaryContentHost.isHidden = false
                setStructureVisible(true)
            } else {
                showStructureFullWorkspace()
            }
            if !results, session.syntaxFileType.hasJSONTree { startJSONStructureIfNeeded() }
        }
        view.window?.makeFirstResponder(results ? searchResultsSidebar : structureSidebar)
    }

    @objc func increaseFontSize(_ sender: Any?) {
        guard session.canAccessSource else { return }
        if isStructuredViewPresentation {
            structureSidebar.changeFullWorkspaceFontSize(by: 1)
        } else if isPrettifyPreviewActive {
            prettifiedViewportView.changeFontSize(by: 1)
            editorView.changeFontSize(by: 1)
        } else {
            editorView.changeFontSize(by: 1)
        }
    }

    @objc func decreaseFontSize(_ sender: Any?) {
        guard session.canAccessSource else { return }
        if isStructuredViewPresentation {
            structureSidebar.changeFullWorkspaceFontSize(by: -1)
        } else if isPrettifyPreviewActive {
            prettifiedViewportView.changeFontSize(by: -1)
            editorView.changeFontSize(by: -1)
        } else {
            editorView.changeFontSize(by: -1)
        }
    }

    @objc func resetFontSize(_ sender: Any?) {
        guard session.canAccessSource else { return }
        if isStructuredViewPresentation {
            structureSidebar.resetFullWorkspaceFontSize()
        } else if isPrettifyPreviewActive {
            prettifiedViewportView.resetFontSize()
            editorView.resetFontSize()
        } else {
            editorView.resetFontSize()
        }
    }

    private var isStructuredViewPresentation: Bool {
        presentationMode == .view && Self.supportsStructure(for: session.syntaxFileType)
    }

    private var isCSVViewPresentation: Bool {
        presentationMode == .view
            && session.syntaxFileType == .csv
            && !isCSVInMemoryMode
    }

    private var isCSVInMemoryPresentation: Bool {
        presentationMode == .view
            && session.syntaxFileType == .csv
            && isCSVInMemoryMode
    }

    private var findBarPresentation: FindBarPresentation {
        !session.isReadOnly && (presentationMode == .edit || isCSVViewPresentation)
            ? .findAndReplace
            : .findOnly
    }

    private var searchOriginRange: Range<Int64> {
        if presentationMode == .view {
            return viewSearchOriginRange ?? session.currentMatch?.byteRange ?? 0..<0
        }
        return editorView.selectedGlobalByteRange
    }

    @objc func undoDocumentEdit(_ sender: Any?) {
        if isPrettifyPreviewActive { endPrettifyPreview(focusEditor: false) }
        guard commitPendingPresentationEdit() else { return }
        if session.undo() { editorView.reloadPreservingSelection() }
    }

    @objc func undo(_ sender: Any?) { undoDocumentEdit(sender) }

    @objc func redoDocumentEdit(_ sender: Any?) {
        if isPrettifyPreviewActive { endPrettifyPreview(focusEditor: false) }
        guard commitPendingPresentationEdit() else { return }
        if session.redo() { editorView.reloadPreservingSelection() }
    }

    @objc func redo(_ sender: Any?) { redoDocumentEdit(sender) }

    @objc func saveACopy(_ sender: Any?) {
        guard commitPendingPresentationEdit() else { return }
        document?.saveACopy(sender)
    }
    @objc func duplicateLighTxtDocument(_ sender: Any?) {
        guard commitPendingPresentationEdit() else { return }
        document?.duplicateLighTxtDocument(sender)
    }

    @objc func showLighTxtHelp(_ sender: Any?) {
        let alert = NSAlert()
        alert.messageText = "LighTxt"
        alert.informativeText = "Open TXT, SCRIPT, JSON, Markdown, SQL, XML, CSV, YAML, or Parquet. Text stays file-backed, while Parquet opens as a read-only table. Use ⌘F to search and the Structure panel for expandable JSON/XML/YAML groups."
        alert.addButton(withTitle: "Done")
        alert.runModal()
    }

    private func stopSourceHighlights() {
        guard let search = sourceHighlightSearch else { return }
        search.cancel()
        sourceHighlightSearch = nil
        session.callbacks.searchRangeExposed = nil
        editorView.setSearchHighlights([])
    }

    @objc private func searchPreferencesDidChange() {
        // Keep the active decoration pass when an unrelated default changes.
        guard LighTxtSettings.shared.search.highlightVisibleMatches != (sourceHighlightSearch != nil) else { return }
        updateSourceHighlights()
    }

    private func updateSourceHighlights() {
        stopSourceHighlights()
        guard LighTxtSettings.shared.search.highlightVisibleMatches,
              !findBar.isHidden, findHeightConstraint.constant > 0,
              presentationMode == .edit, !isPrettifyPreviewActive,
              !session.searchQuery.isEmpty, findBar.query == session.searchQuery else { return }
        let pattern: SearchPattern = session.searchUsesRegularExpression
            ? .regularExpression(session.searchQuery) : .literal(session.searchQuery)
        let options = SearchOptions(
            caseSensitive: session.searchIsCaseSensitive,
            matchesWholeWords: session.searchMatchesWholeWords
        )
        let search = DocumentSearchController { [unowned session] in session.engine }
        sourceHighlightSearch = search
        session.callbacks.searchRangeExposed = { [weak editorView] visible in
            search.findVisible(pattern: pattern, in: visible, options: options) { [weak editorView] ranges in
                editorView?.setSearchHighlights(ranges)
            }
        }
        session.callbacks.searchRangeExposed?(editorView.visibleGlobalByteRange)
    }

    func findBar(
        _ findBar: FindBarView,
        queryDidChange query: String,
        regularExpression: Bool,
        caseSensitive: Bool,
        wholeWords: Bool
    ) {
        session.configureSearch(
            query: query,
            regularExpression: regularExpression,
            caseSensitive: caseSensitive,
            wholeWords: wholeWords
        )
        updateSourceHighlights()
        guard !query.isEmpty else {
            findBar.setStatus("Search this document")
            return
        }
        if isCSVViewPresentation {
            performAutomaticCSVSearch()
        } else {
            session.findNext(backwards: false, from: searchOriginRange)
        }
    }

    func findBarSearchWillChange(_ findBar: FindBarView) {
        stopSourceHighlights()
        let wasShowingSearchResults = sidebarShowsSearchResults
        searchPreviewGeneration &+= 1
        searchPreviewCancellation?.cancel()
        searchPreviewCancellation = nil
        session.cancelSearchOperation()
        session.focusSearchMatch(nil)
        viewSearchOriginRange = nil
        sidebarShowsSearchResults = false
        hasPublishedCSVFindAll = false
        isPublishingCSVFindAll = false
        pendingCSVReplaceCurrent = nil
        isAdvancingAfterCSVReplace = false
        preferredCSVSearchFocusRange = nil
        skipNextCSVSidebarRevealRange = nil
        (installedPrimaryContentView as? CSVTableView)?.clearSearchMatches()
        structureSearchResultsByRange.removeAll(keepingCapacity: true)
        navigationHost.clearResults()
        focusedStructureSearchRange = nil

        if wasShowingSearchResults {
            if isCSVViewPresentation {
                setStructureVisible(false)
            } else if presentationMode == .view, session.syntaxFileType.hasJSONTree {
                restoreJSONStructureAfterSearch()
            }
        }

        findBar.setStatus(findBar.query.isEmpty ? "Search this document" : "Waiting to search…")
        if let notice = session.readOnlyNotice {
            statusBar.setState(notice, busy: false, isError: true)
        } else {
            statusBar.setState("Ready", busy: false)
        }
    }

    func findBarFindNext(_ findBar: FindBarView, backwards: Bool) {
        findBar.recordQuery()
        session.findNext(backwards: backwards, from: searchOriginRange)
    }

    func findBarFindAll(_ findBar: FindBarView) {
        findBar.recordQuery()
        session.findAll()
    }

    func findBarReplaceCurrent(_ findBar: FindBarView, replacement: String) {
        findBar.recordQuery()
        guard findBarPresentation == .findAndReplace else {
            NSSound.beep()
            return
        }
        if isCSVViewPresentation, isAdvancingAfterCSVReplace {
            findBar.setStatus("Finding the next match…")
            return
        }
        if isCSVViewPresentation,
           isPublishingCSVFindAll || pendingCSVReplaceCurrent != nil {
            // Coalesce repeated clicks while the visible row is still being
            // resolved. Replacing a provisional raw match could target a
            // filtered row or the header.
            pendingCSVReplaceCurrent = replacement
            findBar.setStatus("Finding matches…")
            return
        }
        guard commitPendingPresentationEdit() else { return }
        guard !session.searchQuery.isEmpty else {
            findBar.setStatus("Enter text to find")
            return
        }
        if isCSVViewPresentation, session.currentMatch == nil {
            pendingCSVReplaceCurrent = replacement
            findBar.setStatus("Finding matches…")
            performAutomaticCSVSearch()
            return
        }
        let replacingCSVMatch = isCSVViewPresentation
        if replacingCSVMatch { isReplacingCSVSearchMatch = true }
        defer {
            if replacingCSVMatch { isReplacingCSVSearchMatch = false }
        }
        do {
            if let range = try session.replaceCurrent(with: replacement)?.byteRange {
                if isCSVViewPresentation {
                    viewSearchOriginRange = range
                    // The replacement range is not necessarily another match.
                    // Clear it before asynchronous navigation so a rapid
                    // second Replace cannot rewrite the inserted text.
                    session.focusSearchMatch(nil)
                    isAdvancingAfterCSVReplace = true
                    session.findNext(backwards: false, from: range)
                } else {
                    editorView.reloadPreservingSelection()
                    editorView.scrollTo(byteRange: range)
                    session.findNext(backwards: false, from: range)
                }
            } else {
                session.findNext(backwards: false, from: searchOriginRange)
            }
        } catch {
            isAdvancingAfterCSVReplace = false
            findBar.setStatus(error.localizedDescription, isError: true)
        }
    }

    func findBarReplaceAll(_ findBar: FindBarView, replacement: String) {
        findBar.recordQuery()
        guard findBarPresentation == .findAndReplace else {
            NSSound.beep()
            return
        }
        guard commitPendingPresentationEdit() else { return }
        guard !session.searchQuery.isEmpty else {
            findBar.setStatus("Enter text to find")
            return
        }
        isAdvancingAfterCSVReplace = false
        pendingCSVReplaceCurrent = nil
        session.replaceAll(with: replacement) { [weak self] result in
            switch result {
            case .success(let count):
                let noun = count == 1 ? "match" : "matches"
                self?.findBar.setStatus("Replaced \(count.formatted()) \(noun)")
                if self?.isCSVViewPresentation != true {
                    self?.editorView.reloadPreservingSelection()
                }
            case .failure(let error):
                self?.findBar.setStatus(error.localizedDescription, isError: true)
            }
        }
    }

    func findBarDidRequestClose(_ findBar: FindBarView) {
        stopSourceHighlights()
        let wasShowingSearchResults = sidebarShowsSearchResults
        searchPreviewGeneration &+= 1
        searchPreviewCancellation?.cancel()
        searchPreviewCancellation = nil
        sidebarShowsSearchResults = false
        hasPublishedCSVFindAll = false
        isPublishingCSVFindAll = false
        pendingCSVReplaceCurrent = nil
        isAdvancingAfterCSVReplace = false
        preferredCSVSearchFocusRange = nil
        skipNextCSVSidebarRevealRange = nil
        (installedPrimaryContentView as? CSVTableView)?.clearSearchMatches()
        structureSearchResultsByRange.removeAll(keepingCapacity: true)
        navigationHost.clearResults()
        focusedStructureSearchRange = nil
        session.focusSearchMatch(nil)
        session.cancelSearchOperation()
        if presentationMode == .view, wasShowingSearchResults {
            if session.syntaxFileType.hasJSONTree {
                restoreJSONStructureAfterSearch()
            } else if session.syntaxFileType == .csv {
                setStructureVisible(false)
            }
        }
        if let notice = session.readOnlyNotice {
            statusBar.setState(notice, busy: false, isError: true)
        } else {
            statusBar.setState("Ready", busy: false)
        }
        findHeightConstraint.constant = 0
        if !Self.supportsStructure(for: session.syntaxFileType) {
            setStructureVisible(false)
        }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.12
            view.layoutSubtreeIfNeeded()
        }, completionHandler: { [weak self] in
            self?.findBar.isHidden = true
            Task { @MainActor [weak self] in self?.focusCurrentPresentation() }
        })
    }

    func structureSidebar(_ sidebar: StructureSidebarView, revealByteRange range: Range<Int64>) {
        if sidebar === searchResultsSidebar || sidebar === searchContextSidebar {
            viewSearchOriginRange = range
            if presentationMode == .view {
                if session.syntaxFileType == .csv {
                    // A result-row click is newer intent than any Find Next
                    // still scanning in the background.
                    session.cancelSearchOperation()
                    let focusedStatus = "Match at byte \(range.lowerBound.formatted())"
                    findBar.setStatus(focusedStatus)
                    statusBar.setState(focusedStatus, busy: false)
                    if let result = structureSearchResultsByRange[range] {
                        session.focusSearchMatch(result.match)
                    }
                    let suppressDuplicateReveal = skipNextCSVSidebarRevealRange == range
                    if skipNextCSVSidebarRevealRange != nil {
                        skipNextCSVSidebarRevealRange = nil
                    }
                    if isPublishingCSVFindAll {
                        preferredCSVSearchFocusRange = range
                    }
                    focusedStructureSearchRange = range
                    csvTableView.focusSearchMatch(range)
                    if suppressDuplicateReveal { return }
                    revealCSVSearchMatch(range)
                    if isPublishingCSVFindAll {
                        // The replacement panel will select this same result;
                        // that programmatic selection need not reveal it twice.
                        skipNextCSVSidebarRevealRange = range
                    }
                    return
                }
                if let result = structureSearchResultsByRange[range] {
                    session.focusSearchMatch(result.match)
                }
                if focusedStructureSearchRange == range {
                    statusBar.setState(
                        "Viewing match at byte \(range.lowerBound.formatted())",
                        busy: false
                    )
                    return
                }
                if session.syntaxFileType.hasJSONTree,
                   let result = structureSearchResultsByRange[range] {
                    revealJSONSearchResult(result)
                    return
                }
                // Keep View authoritative. For the bounded XML/YAML structure
                // adapters, quietly move the hidden editor window as well so
                // closing/changing the search can restore the surrounding
                // off-viewport groups without ever entering Edit.
                if session.syntaxFileType == .yaml || session.syntaxFileType == .xml {
                    editorView.scrollTo(byteRange: range, select: false)
                }
                statusBar.setState(
                    "Viewing match at byte \(range.lowerBound.formatted())",
                    busy: false
                )
            } else {
                if let result = structureSearchResultsByRange[range] {
                    session.focusSearchMatch(result.match)
                }
                revealPendingRangeInEditor(range)
            }
        } else if presentationMode == .view {
            pendingEditRevealRange = range
            statusBar.setState(
                "Selected JSON value at byte \(range.lowerBound.formatted())  ·  choose Source to modify",
                busy: false
            )
        } else {
            revealPendingRangeInEditor(range)
        }
    }

    func structureSidebar(
        _ sidebar: StructureSidebarView,
        didRequestChildrenFor node: StructureSidebarNode
    ) {
        guard sidebar === structureSidebar else { return }
        requestJSONChildren(forParentIdentifier: node.identifier)
    }

    func structureSidebar(
        _ sidebar: StructureSidebarView,
        didActivate node: StructureSidebarNode
    ) -> Bool {
        guard sidebar === structureSidebar, node.role == .loadMore,
              let parentIdentifier = jsonLoadMoreParentByIdentifier[node.identifier] else {
            return false
        }
        requestJSONChildren(forParentIdentifier: parentIdentifier)
        return true
    }

    func structureSidebar(
        _ sidebar: StructureSidebarView,
        contextMenuFor node: StructureSidebarNode
    ) -> NSMenu? {
        guard presentationMode == .view,
              session.syntaxFileType.hasJSONTree,
              sidebar === structureSidebar,
              node.role == .content,
              let index = jsonStructureController.index,
              index.isOpen,
              jsonPresentedGeneration == index.generation,
              let jsonNode = jsonNodeBySidebarIdentifier[node.identifier],
              jsonNode.kind != .document,
              jsonNode.kind != .invalid else { return nil }

        let menu = NSMenu(title: "JSON")
        menu.autoenablesItems = false
        switch jsonNode.kind {
        case .string, .number, .boolean, .null:
            menu.addItem(jsonCopyMenuItem(
                title: "Copy Value",
                action: #selector(copyJSONValueFromMenu(_:)),
                identifier: node.identifier
            ))
        case .object, .array:
            menu.addItem(jsonCopyMenuItem(
                title: "Copy Object",
                action: #selector(copyJSONObjectFromMenu(_:)),
                identifier: node.identifier
            ))
        case .document, .invalid:
            return nil
        }
        menu.addItem(.separator())
        menu.addItem(jsonCopyMenuItem(
            title: "Copy Path",
            action: #selector(copyJSONPathFromMenu(_:)),
            identifier: node.identifier
        ))
        if JSONValueExport.canExport(jsonNode) {
            menu.addItem(.separator())
            if jsonNode.kind == .array {
                menu.addItem(jsonCopyMenuItem(
                    title: "Open Array as Table…",
                    action: #selector(openJSONArrayFromMenu(_:)),
                    identifier: node.identifier
                ))
            }
            menu.addItem(jsonCopyMenuItem(
                title: "Export Complete JSON Value…",
                action: #selector(exportJSONValueFromMenu(_:)),
                identifier: node.identifier
            ))
        }
        return menu
    }

    func structureSidebarDidRequestClose(_ sidebar: StructureSidebarView) {
        if isStructuredViewPresentation {
            selectNavigationTab(results: false)
        } else {
            setStructureVisible(false)
        }
    }

    private func requestJSONChildren(forParentIdentifier parentIdentifier: String) {
        guard presentationMode == .view,
              session.syntaxFileType.hasJSONTree,
              let index = jsonStructureController.index,
              let parent = jsonNodeBySidebarIdentifier[parentIdentifier],
              !jsonLoadingParents.contains(parentIdentifier) else { return }
        let cursor = jsonCursorByParentIdentifier[parentIdentifier]
        jsonLoadingParents.insert(parentIdentifier)
        structureSidebar.setChildState(.loading, for: parentIdentifier)
        let requestGeneration = jsonSidebarRequestGeneration
        let request = jsonStructureController.requestChildren(
            of: parent,
            cursor: cursor,
            limit: jsonPageSize
        ) { [weak self] result in
            guard let self, self.jsonSidebarRequestGeneration == requestGeneration else { return }
            switch result {
            case .failure(let error):
                self.jsonLoadingParents.remove(parentIdentifier)
                self.structureSidebar.setChildState(.unloaded, for: parentIdentifier)
                self.statusBar.setState(error.localizedDescription, busy: false, isError: true)
            case .success(let page):
                // Child labels perform bounded source reads. Decode the whole
                // page away from MainActor, then publish one UI batch.
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    let previews = page.nodes.map { try? index.preview(for: $0) }
                    let batch = JSONSidebarPreviewBatch(page: page, previews: previews)
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.jsonSidebarRequestGeneration == requestGeneration else { return }
                        self.publishJSONPage(
                            batch,
                            parent: parent,
                            parentIdentifier: parentIdentifier,
                            index: index
                        )
                    }
                }
            }
        }
        if request == nil {
            jsonLoadingParents.remove(parentIdentifier)
        }
    }

    private func publishJSONPage(
        _ batch: JSONSidebarPreviewBatch,
        parent: JSONStructureNode,
        parentIdentifier: String,
        index: JSONStructureIndex
    ) {
        guard jsonStructureController.index === index,
              index.isOpen,
              jsonLoadingParents.remove(parentIdentifier) != nil else { return }

        // Valid JSON has one document child. Promote that real object/array to
        // the visible root so users land directly on top-level keys instead of
        // drilling through “JSON document → Root value”. Malformed multi-root
        // input keeps the synthetic document node as an honest fallback.
        if parent.kind == .document, !index.isJSONLines,
           batch.page.nodes.count == 1,
           batch.page.nextCursor == nil,
           let node = batch.page.nodes.first {
            let preview = batch.previews.first ?? nil
            resetJSONSidebarState()
            jsonPresentedGeneration = index.generation
            let identifier = jsonSidebarIdentifier(for: node, index: index)
            jsonNodeBySidebarIdentifier[identifier] = node
            jsonRootSidebarIdentifier = identifier
            let title: String
            switch node.kind {
            case .object: title = "Root object"
            case .array: title = "Root array"
            default: title = "Root value"
            }
            var subtitle = jsonSubtitle(for: node, preview: preview)
            if node.containsErrors { subtitle += "  ·  contains syntax issues" }
            if !node.isComplete { subtitle += "  ·  incomplete" }
            let rootNode = StructureSidebarNode(
                identifier: identifier,
                title: title,
                subtitle: subtitle,
                valueText: jsonValueText(for: node, preview: preview),
                valueType: jsonTypeLabel(for: node),
                webLinks: jsonWebLinks(for: preview),
                range: node.byteRange,
                kind: syntaxFoldKind(for: node.kind),
                childState: node.kind.isContainer && (node.childCount ?? 0) > 0 ? .unloaded : .leaf
            )
            structureSidebar.applyTreeSnapshot(
                [rootNode],
                title: "JSON Explorer",
                scope: jsonIndexScope(index),
                documentByteCount: index.sourceByteCount,
                preservingExpansion: false
            )
            updateJSONReadyStatus(index)
            return
        }

        let pageNodes = batch.page.nodes.enumerated().map { offset, node in
            let preview = offset < batch.previews.count ? batch.previews[offset] : nil
            let ordinal = batch.page.firstChildOrdinal + Int64(offset)
            let sidebarNode = makeJSONSidebarNode(
                node,
                preview: preview,
                ordinal: ordinal,
                parent: parent,
                index: index
            )
            jsonNodeBySidebarIdentifier[sidebarNode.identifier] = node
            jsonParentIdentifierBySidebarIdentifier[sidebarNode.identifier] = parentIdentifier
            switch parent.kind {
            case .object:
                jsonPathComponentBySidebarIdentifier[sidebarNode.identifier] = .member(node)
            case .array:
                jsonPathComponentBySidebarIdentifier[sidebarNode.identifier] = .index(ordinal)
            case .document, .string, .number, .boolean, .null, .invalid:
                jsonPathComponentBySidebarIdentifier[sidebarNode.identifier] = .unavailable
            }
            return sidebarNode
        }

        let continuation: StructureSidebarNode?
        if let nextCursor = batch.page.nextCursor {
            jsonCursorByParentIdentifier[parentIdentifier] = nextCursor
            let loadedCount = batch.page.firstChildOrdinal + Int64(batch.page.nodes.count)
            let totalCount = max(loadedCount, parent.childCount ?? loadedCount)
            let continuationIdentifier = "\(parentIdentifier):load-more"
            jsonLoadMoreParentByIdentifier[continuationIdentifier] = parentIdentifier
            continuation = StructureSidebarNode(
                identifier: continuationIdentifier,
                title: "Load more…",
                subtitle: index.isJSONLines && parent.kind == .document
                    ? "Continue at record \((loadedCount + 1).formatted()) of \(totalCount.formatted())"
                    : "\(loadedCount.formatted()) of \(totalCount.formatted()) children loaded",
                range: parent.byteRange.lowerBound..<parent.byteRange.lowerBound,
                kind: nil,
                role: .loadMore,
                childState: .leaf
            )
        } else {
            jsonCursorByParentIdentifier.removeValue(forKey: parentIdentifier)
            continuation = nil
        }

        structureSidebar.appendChildren(
            of: parentIdentifier,
            page: pageNodes,
            continuation: continuation,
            final: batch.page.nextCursor == nil
        )
        if pendingTreeAnchor != nil {
            restoreTreeAnchor(in: pageNodes, parent: parent, parentIdentifier: parentIdentifier,
                              hasMore: continuation != nil)
        }
        let loaded = batch.page.firstChildOrdinal + Int64(batch.page.nodes.count)
        let total = parent.childCount ?? loaded
        if index.isJSONLines, parent.kind == .document {
            if revealFirstJSONRecordAfterJump, let first = pageNodes.first {
                revealFirstJSONRecordAfterJump = false
                structureSidebar.revealNode(withIdentifier: first.identifier)
            }
            statusBar.setState("Showing records \(firstDisplayedJSONRecord.formatted())–\(loaded.formatted()) of \(total.formatted())")
            return
        }
        statusBar.setState(
            batch.page.nextCursor == nil
                ? "Loaded all \(total.formatted()) children"
                : "Loaded \(loaded.formatted()) of \(total.formatted()) children",
            busy: false
        )
    }

    private func restoreTreeAnchor(
        in page: [StructureSidebarNode],
        parent: JSONStructureNode,
        parentIdentifier: String,
        hasMore: Bool
    ) {
        guard var anchor = pendingTreeAnchor, parent.byteRange.contains(anchor.byte) else { return }
        pendingTreeAnchor = nil
        anchor.remainingPages -= 1
        if let target = page.first(where: {
            $0.range.lowerBound == anchor.byte || $0.range.contains(anchor.byte)
        }) {
            let descend = target.range.lowerBound != anchor.byte && target.isExpandable
                && anchor.remainingPages > 0
            if descend { pendingTreeAnchor = anchor }
            structureSidebar.restoreTreePosition(at: target, expand: descend)
        } else if hasMore, let last = page.last, last.range.upperBound <= anchor.byte {
            if anchor.remainingPages > 0 {
                pendingTreeAnchor = anchor
                requestJSONChildren(forParentIdentifier: parentIdentifier)
            } else {
                structureSidebar.restoreTreePosition(at: last, expand: false)
            }
        }
    }

    private func jsonSidebarIdentifier(
        for node: JSONStructureNode,
        index: JSONStructureIndex
    ) -> String {
        "json:\(index.generation):\(node.kind.rawValue):\(node.byteRange.lowerBound)"
    }

    private func jsonCopyMenuItem(
        title: String,
        action: Selector,
        identifier: String
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.representedObject = identifier
        item.isEnabled = true
        return item
    }

    private func jsonSelection(_ identifier: String) -> (JSONStructureIndex, JSONStructureNode)? {
        guard presentationMode == .view, session.syntaxFileType.hasJSONTree, !sidebarShowsSearchResults,
              let index = jsonStructureController.index, index.isOpen,
              jsonPresentedGeneration == index.generation,
              let node = jsonNodeBySidebarIdentifier[identifier] else {
            statusBar.setState("The selected JSON row is no longer available.", busy: false, isError: true)
            return nil
        }
        return (index, node)
    }

    @objc private func openJSONArrayFromMenu(_ sender: NSMenuItem) {
        guard let window = view.window, let identifier = sender.representedObject as? String,
              let (index, array) = jsonSelection(identifier), array.kind == .array else { return }
        let panel = JSONArrayTablePanel(index: index, array: array)
        panel.sourceUnavailableReason = { [weak self] in self?.session.readOnlyNotice }
        window.beginSheet(panel) { [weak self] _ in
            guard let self, let range = panel.sourceRange, self.presentationMode == .view,
                  self.jsonStructureController.index === index, index.isOpen,
                  self.session.canAccessSource else { return }
            self.pendingEditRevealRange = range
            self.setPresentationMode(.edit, notifyIntegration: true)
        }
    }

    @objc private func exportJSONValueFromMenu(_ sender: NSMenuItem) {
        guard let window = view.window, jsonExportCancellation == nil,
              let identifier = sender.representedObject as? String,
              let (index, node) = jsonSelection(identifier) else { return }
        let selection: JSONValueExport
        do {
            selection = try JSONValueExport(
                index: index, node: node, sourceURL: document?.fileURL ?? session.originalSourceURL
            )
        } catch {
            window.presentError(error)
            return
        }
        let panel = NSSavePanel()
        panel.title = "Export Complete JSON Value"
        panel.prompt = "Export"
        panel.nameFieldStringValue = "value.json"
        panel.allowedContentTypes = [.json]
        panel.isExtensionHidden = false
        panel.canCreateDirectories = true
        panel.beginSheetModal(for: window) { [weak self, weak window] response in
            guard response == .OK, let self, let window, let url = panel.url else { return }
            self.exportJSON(selection, to: url, in: window)
        }
    }

    private func exportJSON(_ selection: JSONValueExport, to destination: URL, in window: NSWindow) {
        let access = destination.startAccessingSecurityScopedResource()
        let expected: FileFingerprint?
        do {
            expected = try TabularExportSink.expectedDestination(at: destination)
        } catch {
            if access { destination.stopAccessingSecurityScopedResource() }
            window.presentError(error)
            return
        }
        let cancellation = CancellationToken()
        jsonExportCancellation = cancellation
        let progress = NSProgressIndicator(frame: NSRect(x: 0, y: 0, width: 300, height: 16))
        progress.isIndeterminate = false
        progress.maxValue = 1
        let alert = NSAlert()
        alert.messageText = "Exporting JSON…"
        alert.informativeText = destination.lastPathComponent
        alert.accessoryView = progress
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        alert.beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn { cancellation.cancel() }
        }
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                defer { if access { destination.stopAccessingSecurityScopedResource() } }
                return Result {
                    var lastPercent = 0
                    try selection.write(
                        to: destination, expectedDestination: expected, cancellation: cancellation
                    ) { update in
                        let percent = Int(update.fractionCompleted * 100)
                        guard percent > lastPercent else { return }
                        lastPercent = percent
                        DispatchQueue.main.async { progress.doubleValue = update.fractionCompleted }
                    }
                }
            }.value
            alert.window.sheetParent?.endSheet(alert.window, returnCode: .abort)
            guard let self, self.jsonExportCancellation === cancellation else { return }
            self.jsonExportCancellation = nil
            switch result {
            case .success:
                self.statusBar.setState("Exported JSON to " + destination.lastPathComponent, busy: false)
            case .failure(is CancellationError):
                self.statusBar.setState("JSON export cancelled", busy: false)
            case let .failure(error):
                self.statusBar.setState(error.localizedDescription, busy: false, isError: true)
            }
        }
    }

    @objc private func copyJSONValueFromMenu(_ sender: NSMenuItem) {
        beginJSONCopy(.value, from: sender)
    }

    @objc private func copyJSONObjectFromMenu(_ sender: NSMenuItem) {
        beginJSONCopy(.object, from: sender)
    }

    @objc private func copyJSONPathFromMenu(_ sender: NSMenuItem) {
        beginJSONCopy(.path, from: sender)
    }

    private func beginJSONCopy(_ request: JSONSidebarCopyRequest, from sender: NSMenuItem) {
        guard let identifier = sender.representedObject as? String else {
            statusBar.setState("Could not copy JSON: the selected row is no longer available.", busy: false, isError: true)
            return
        }
        beginJSONCopy(request, identifier: identifier)
    }

    private func beginJSONCopy(_ request: JSONSidebarCopyRequest, identifier: String) {
        guard let (index, node) = jsonSelection(identifier) else { return }

        let pathSegments: [JSONStructurePathSegment]?
        if request == .path {
            guard let resolved = jsonPathSegments(for: identifier) else {
                statusBar.setState("Could not copy JSON path: this row has no exact path.", busy: false, isError: true)
                return
            }
            pathSegments = resolved
        } else {
            pathSegments = nil
        }

        statusBar.setState("Preparing \(request.subject)…", busy: true)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result: Result<JSONSidebarPasteboardPayload, Error>
            do {
                let payload: JSONSidebarPasteboardPayload
                switch request {
                case .value:
                    let copy = try index.copyText(for: node, kind: .scalarValue)
                    payload = JSONSidebarPasteboardPayload(
                        text: copy.text,
                        wasTruncated: copy.wasTruncated
                    )
                case .object:
                    let copy = try index.copyText(for: node, kind: .containerJSON)
                    payload = JSONSidebarPasteboardPayload(
                        text: copy.text,
                        wasTruncated: copy.wasTruncated
                    )
                case .path:
                    payload = JSONSidebarPasteboardPayload(
                        text: try index.jsonPath(for: pathSegments ?? []),
                        wasTruncated: false
                    )
                }
                result = .success(payload)
            } catch {
                result = .failure(error)
            }
            DispatchQueue.main.async { [weak self] in
                self?.finishJSONCopy(
                    result,
                    request: request,
                    identifier: identifier,
                    node: node,
                    index: index
                )
            }
        }
    }

    private func finishJSONCopy(
        _ result: Result<JSONSidebarPasteboardPayload, Error>,
        request: JSONSidebarCopyRequest,
        identifier: String,
        node: JSONStructureNode,
        index: JSONStructureIndex
    ) {
        guard presentationMode == .view,
              session.syntaxFileType.hasJSONTree,
              !sidebarShowsSearchResults,
              jsonStructureController.index === index,
              index.isOpen,
              jsonPresentedGeneration == index.generation,
              jsonNodeBySidebarIdentifier[identifier] == node else {
            statusBar.setState("JSON changed before the copy completed.", busy: false, isError: true)
            return
        }

        switch result {
        case let .failure(error):
            statusBar.setState(
                "Could not copy \(request.subject): \(error.localizedDescription)",
                busy: false,
                isError: true
            )
        case let .success(payload):
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            guard pasteboard.setString(payload.text, forType: .string) else {
                statusBar.setState("Could not write \(request.subject) to the clipboard.", busy: false, isError: true)
                return
            }
            if payload.wasTruncated {
                statusBar.setState(
                    "Copied \(request.subject) preview  ·  \(payload.text.count.formatted()) characters  ·  truncated",
                    busy: false
                )
            } else {
                statusBar.setState("Copied \(request.subject)", busy: false)
            }
        }
    }

    private func jsonPathSegments(for identifier: String) -> [JSONStructurePathSegment]? {
        guard let rootIdentifier = jsonRootSidebarIdentifier,
              jsonNodeBySidebarIdentifier[identifier] != nil else { return nil }
        var currentIdentifier = identifier
        var reversed: [JSONStructurePathSegment] = []
        var visited: Set<String> = []
        while currentIdentifier != rootIdentifier {
            guard visited.insert(currentIdentifier).inserted,
                  visited.count <= 4_096,
                  let parentIdentifier = jsonParentIdentifierBySidebarIdentifier[currentIdentifier],
                  jsonNodeBySidebarIdentifier[parentIdentifier] != nil,
                  let component = jsonPathComponentBySidebarIdentifier[currentIdentifier] else {
                return nil
            }
            if session.syntaxFileType == .jsonLines, parentIdentifier == rootIdentifier { break }
            switch component {
            case let .member(node): reversed.append(.member(node))
            case let .index(ordinal): reversed.append(.index(ordinal))
            case .unavailable: return nil
            }
            currentIdentifier = parentIdentifier
        }
        return Array(reversed.reversed())
    }

    private func makeJSONSidebarNode(
        _ node: JSONStructureNode,
        preview: JSONStructureNodePreview?,
        ordinal: Int64,
        parent: JSONStructureNode,
        index: JSONStructureIndex
    ) -> StructureSidebarNode {
        let title: String
        if let key = preview?.key {
            let cleanKey = sanitizedJSONText(key, maximumCharacters: 120)
            title = cleanKey.isEmpty ? "“”" : cleanKey + ((preview?.keyWasTruncated ?? false) ? "…" : "")
        } else if parent.kind == .array {
            title = "[\(ordinal.formatted())]"
        } else if parent.kind == .document, index.isJSONLines {
            title = "Record \((ordinal + 1).formatted())"
        } else if parent.kind == .document {
            title = (parent.childCount ?? 0) == 1 ? "Root value" : "Root value \((ordinal + 1).formatted())"
        } else {
            title = "Member \((ordinal + 1).formatted())"
        }

        var subtitle = jsonSubtitle(for: node, preview: preview)
        if let issue = node.recordIssue { subtitle = issue.message }
        else if node.containsErrors { subtitle += "  ·  contains syntax issues" }
        if !node.isComplete, node.recordIssue == nil { subtitle += "  ·  incomplete" }
        return StructureSidebarNode(
            identifier: jsonSidebarIdentifier(for: node, index: index),
            title: title,
            subtitle: subtitle,
            valueText: jsonValueText(for: node, preview: preview),
            valueType: jsonTypeLabel(for: node),
            webLinks: jsonWebLinks(for: preview),
            range: node.byteRange,
            kind: syntaxFoldKind(for: node.kind),
            childState: node.kind.isContainer && (node.childCount ?? 0) > 0 ? .unloaded : .leaf
        )
    }

    private func jsonSubtitle(
        for node: JSONStructureNode,
        preview: JSONStructureNodePreview?
    ) -> String {
        let value = sanitizedJSONText(preview?.value ?? "", maximumCharacters: 180)
        let suffix = (preview?.valueWasTruncated ?? false) ? "…" : ""
        switch node.kind {
        case .document: return value.isEmpty ? "JSON document" : value
        case .object: return value.isEmpty ? "Object" : value
        case .array: return value.isEmpty ? "Array" : value
        case .string: return "String  ·  “\(value)\(suffix)”"
        case .number: return "Number  ·  \(value)\(suffix)"
        case .boolean: return "Boolean  ·  \(value)\(suffix)"
        case .null: return "Null"
        case .invalid: return "Invalid JSON  ·  \(value)\(suffix)"
        }
    }

    private func jsonTypeLabel(for node: JSONStructureNode) -> String {
        switch node.kind {
        case .document: return "JSON"
        case .object: return "Object"
        case .array: return "Array"
        case .string: return "String"
        case .number: return "Number"
        case .boolean: return "Boolean"
        case .null: return "Null"
        case .invalid: return "Invalid"
        }
    }

    private func jsonWebLinks(for preview: JSONStructureNodePreview?) -> [JSONWebLink] {
        guard let preview, !preview.webLinks.isEmpty else { return [] }
        let displayed = sanitizedJSONText(preview.value, maximumCharacters: 180)
        return preview.webLinks.compactMap { $0.inQuotedText(displayed) }
    }

    private func jsonValueText(for node: JSONStructureNode, preview: JSONStructureNodePreview?) -> String {
        if let issue = node.recordIssue { return issue.message }
        let raw = sanitizedJSONText(preview?.value ?? "", maximumCharacters: 180)
        let shortened = preview.map { $0.valueWasTruncated || $0.value.count > 180 } ?? false
        let suffix = shortened ? "…" : ""
        func counted(_ noun: String) -> String {
            let count = node.childCount ?? 0
            return "\(count.formatted()) \(noun)\(count == 1 ? "" : "s")"
        }
        var value: String
        switch node.kind {
        case .string: value = "“\(raw)\(suffix)”"
        case .null: value = "null"
        case .object: value = counted("member")
        case .array: value = counted("item")
        case .document: value = counted("root value")
        default: value = raw + suffix
        }
        if node.containsErrors { value += " · syntax issue" }
        if !node.isComplete { value += " · incomplete" }
        return value
    }

    private func sanitizedJSONText(_ text: String, maximumCharacters: Int) -> String {
        let flattened = text
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
        return String(flattened.prefix(maximumCharacters))
    }

    private func syntaxFoldKind(for kind: JSONStructureNodeKind) -> SyntaxFoldKind {
        switch kind {
        case .document, .object: return .object
        case .array: return .array
        case .string, .number, .boolean, .null, .invalid: return .scalar
        }
    }

    private func revealPendingRangeInEditor(_ range: Range<Int64>) {
        // Huge containers cannot be selected wholesale inside a bounded byte
        // window. Their exact start remains the edit target; bounded values are
        // selected in full.
        let maximumSelection = Int64(VirtualTextEditorView.maximumViewportBytes / 2)
        let target = range.count <= maximumSelection
            ? range
            : range.lowerBound..<range.lowerBound
        editorView.scrollTo(byteRange: target)
    }

    private func setPrettifyPreviewEnabled(_ enabled: Bool) {
        if enabled {
            beginPrettifyPreview()
        } else {
            endPrettifyPreview(focusEditor: true)
        }
    }

    private func beginPrettifyPreview() {
        let fileType = session.syntaxFileType
        guard presentationMode == .edit,
              fileType == .json || fileType == .yaml,
              session.canAccessSource else {
            header.setPrettifyOn(false)
            NSSound.beep()
            return
        }

        if !findBar.isHidden { findBarDidRequestClose(findBar) }
        let documentSnapshot: DocumentSnapshot
        let viewport: EditorViewportPresentationSnapshot
        do {
            documentSnapshot = try session.editorSnapshot()
            viewport = try editorView.presentationSnapshot()
        } catch {
            header.setPrettifyOn(false)
            statusBar.setState(error.localizedDescription, busy: false, isError: true)
            return
        }
        prettifyGeneration &+= 1
        let generation = prettifyGeneration
        let cancellation = CancellationToken()
        prettifyCancellation?.cancel()
        prettifyCancellation = cancellation
        prettifySourceRevision = documentSnapshot.revision

        prettifiedViewportView.showLoading(fileType: fileType, byteRange: viewport.byteRange)
        installPrimaryContentView(prettifiedViewportView)
        header.setPrettifyOn(true)
        refreshChrome()
        statusBar.setState("Preparing a bounded read-only Prettify preview…", busy: true)
        view.window?.makeFirstResponder(prettifiedViewportView)

        Task.detached(priority: .userInitiated) { [viewport, fileType, cancellation] in
            let result = try? ViewportPrettifier.prettify(
                viewport.data,
                as: fileType,
                viewportRange: viewport.byteRange,
                documentByteCount: viewport.documentByteCount,
                leadingContext: viewport.leadingContext,
                leadingContextStartByteOffset: viewport.leadingContextStartByteOffset,
                cancellation: cancellation
            )
            await MainActor.run { [weak self] in
                guard let self,
                      !cancellation.isCancelled,
                      generation == self.prettifyGeneration,
                      self.isPrettifyPreviewActive,
                      self.presentationMode == .edit,
                      self.session.syntaxFileType == fileType,
                      let currentRevision = try? self.session.editorSnapshot().revision,
                      currentRevision == documentSnapshot.revision,
                      self.prettifySourceRevision == currentRevision else { return }
                guard let result else {
                    self.statusBar.setState("Prettify preview was cancelled", busy: false)
                    return
                }
                self.prettifiedViewportView.show(result, fileType: self.session.syntaxFileType)
                if let y = self.pendingPrettifiedY {
                    self.pendingPrettifiedY = nil
                    self.prettifiedViewportView.verticalScrollPosition = y
                }
                self.statusBar.setState(result.status, busy: false, isError: !result.didPrettify)
            }
        }
    }

    private func endPrettifyPreview(focusEditor: Bool) {
        waitingToPrettify = false
        pendingPrettifiedY = nil
        prettifyGeneration &+= 1
        prettifyCancellation?.cancel()
        prettifyCancellation = nil
        prettifySourceRevision = nil
        header.setPrettifyOn(false)
        guard isPrettifyPreviewActive else { return }
        restoreEditorAsPrimaryContent()
        statusBar.updateByteWindow(
            lastEditorViewport,
            totalByteCount: session.byteCount
        )
        statusBar.setState("Ready", busy: false)
        refreshChrome()
        if focusEditor { view.window?.makeFirstResponder(editorView) }
    }

    /// Installs a format-specific renderer in the primary split pane. Passing
    /// the editor restores the default byte-window editing surface.
    func installPrimaryContentView(_ contentView: NSView) {
        guard installedPrimaryContentView !== contentView else { return }
        if installedPrimaryContentView === editorView, contentView !== editorView {
            detachedEditorPresentationState = editorView.capturePresentationState()
        }
        (installedPrimaryContentView as? MarkdownPreviewView)?.deactivate()
        (installedPrimaryContentView as? CSVTableView)?.deactivate()
        (installedPrimaryContentView as? ParquetTableView)?.deactivate()
        primaryContentHost.subviews.forEach { $0.removeFromSuperview() }
        contentView.translatesAutoresizingMaskIntoConstraints = false
        primaryContentHost.addSubview(contentView)
        installedPrimaryContentView = contentView
        NSLayoutConstraint.activate([
            contentView.leadingAnchor.constraint(equalTo: primaryContentHost.leadingAnchor),
            contentView.trailingAnchor.constraint(equalTo: primaryContentHost.trailingAnchor),
            contentView.topAnchor.constraint(equalTo: primaryContentHost.topAnchor),
            contentView.bottomAnchor.constraint(equalTo: primaryContentHost.bottomAnchor)
        ])
        if contentView === editorView, let state = detachedEditorPresentationState {
            detachedEditorPresentationState = nil
            editorView.restorePresentationState(state)
        }
    }

#if LIGHTXT_RUNTIME_QA
    var qaIsPrettifyPreviewActive: Bool { isPrettifyPreviewActive }
    var qaJSONOutlineReady: Bool {
        guard let root = jsonRootSidebarIdentifier, let node = jsonNodeBySidebarIdentifier[root] else { return false }
        return jsonPresentedGeneration != nil && node.kind != .document && jsonLoadingParents.isEmpty
    }
    var qaJSONOutlineIdentity: String? { jsonRootSidebarIdentifier }
    var qaSearchResultCount: Int { structureSearchResultsByRange.count }
    var qaSearchResultPublications: Int { runtimeQAResultPublicationCount }
    var qaShowsSearchResults: Bool { sidebarShowsSearchResults }
    var qaShowsJSONSearchContext: Bool { installedPrimaryContentView === searchContextSidebar && !primaryContentHost.isHidden }
    var qaIsTreePresentation: Bool { presentationMode == .view && isStructuredViewPresentation }
    func qaBeginJSONFind(_ query: String) {
        showFindPanel(nil)
        findBar.query = query
        session.findAll()
    }
    func qaSelectNavigationResults(_ selected: Bool) { selectNavigationTab(results: selected) }
    func qaActivateJSONSearchResult() { searchResultsSidebar.runtimeQAActivateSearchResult(at: 0) }
    func qaRepeatFindAll() { session.findAll() }
    func qaCloseResultsPane() { structureSidebarDidRequestClose(searchResultsSidebar) }
    var qaPrettifyPreviewText: String { prettifiedViewportView.qaText }
    var qaPrettifyPreviewStatus: String { prettifiedViewportView.qaStatus }
    var qaIsResidentPresentationPurged: Bool {
        guard editorView.hasPurgedRebuildableResidentMemory else { return false }
        if let table = installedPrimaryContentView as? CSVTableView {
            return table.hasPurgedRebuildableResidentMemory
        }
        if let table = installedPrimaryContentView as? ParquetTableView {
            return table.hasPurgedRebuildableResidentMemory
        }
        return true
    }

    func qaPrepareCSVExportProbe(_ probe: @escaping () -> Void) {
        runtimeQAExportProbe = probe
        setPresentationMode(.view, notifyIntegration: true)
    }

    var qaIsExportControlReady: Bool {
        header.qaExportIsVisible
            && header.qaExportIsEnabled
            && canExportCurrentView
    }

    func qaActivateExportControl() {
        header.qaActivateExport()
    }

    func qaPrepareDocumentOutputProbes(
        exportPDF: (() -> Void)?,
        print: (() -> Void)?
    ) {
        runtimeQAPDFExportProbe = exportPDF
        runtimeQAPrintProbe = print
        setPresentationMode(.view, notifyIntegration: true)
    }

    var qaCanExportCurrentDocumentAsPDF: Bool { canExportCurrentDocumentAsPDF }
    var qaCanPrintCurrentDocument: Bool { canPrintCurrentDocument }

    func qaActivatePDFExport() {
        exportCurrentDocumentAsPDF()
    }

    func qaActivatePrint() {
        printCurrentDocument()
    }

    var qaIsReloadControlReady: Bool {
        header.qaReloadIsVisible && header.qaReloadIsEnabled
    }

    var qaIsParquetTableReady: Bool {
        (installedPrimaryContentView as? ParquetTableView)?.runtimeQAIsReady == true
    }

    var qaIsCSVMemoryControlReady: Bool {
        (installedPrimaryContentView as? CSVTableView)?.runtimeQALoadInMemoryControlIsReady == true
    }

    func qaActivateCSVMemoryControl() {
        (installedPrimaryContentView as? CSVTableView)?.runtimeQARequestLoadInMemory()
    }

    var qaIsCSVInMemoryTableReady: Bool {
        isCSVInMemoryPresentation
            && (installedPrimaryContentView as? ParquetTableView)?.runtimeQAIsReady == true
            && statusBar.qaMemoryBadgeText.hasPrefix("IN-MEMORY CSV")
    }

    func qaReturnToFileBackedCSV() {
        returnToFileBackedCSV()
    }

    func qaActivateReloadControl() {
        header.qaActivateReload()
    }

    func qaBeginCSVFind(query: String) {
        setPresentationMode(.view, notifyIntegration: true)
        showFindPanel(nil)
        findBar.query = query
    }

    var qaCSVFindResultCount: Int? {
        guard isCSVViewPresentation,
              hasPublishedCSVFindAll,
              sidebarShowsSearchResults else { return nil }
        return structureSearchResultsByRange.count
    }

    var qaCSVFindSupportsReplace: Bool {
        isCSVViewPresentation
            && !findBar.qaSecondRowIsHidden
            && findBar.qaReplaceControlsAreEnabled
    }

    var qaCSVFocusedMatchRange: Range<Int64>? {
        guard isCSVViewPresentation else { return nil }
        return session.currentMatch?.byteRange
    }

    var qaCSVSelectedDisplayedRow: Int {
        csvTableView.runtimeQASelectedDisplayedRow
    }

    var qaCSVFindResultSubtitles: [String] {
        searchResultsSidebar.runtimeQASearchSubtitles
    }

    var qaCSVCollapseAllIsHidden: Bool {
        searchResultsSidebar.runtimeQACollapseAllButtonIsHidden
    }

    var qaCSVFindStatus: String { findBar.qaStatusText }

    var qaCSVFindIsClosed: Bool {
        findBar.isHidden
            && !sidebarShowsSearchResults
            && !hasPublishedCSVFindAll
            && !isPublishingCSVFindAll
    }

    func qaCSVFindNext() {
        findBarFindNext(findBar, backwards: false)
    }

    func qaActivateCSVFindResult(at index: Int) {
        searchResultsSidebar.runtimeQAActivateSearchResult(at: index)
    }

    func qaCSVReplaceCurrent(with replacement: String) {
        findBarReplaceCurrent(findBar, replacement: replacement)
    }

    func qaCSVReplaceAll(with replacement: String) {
        findBarReplaceAll(findBar, replacement: replacement)
    }

    func qaCloseCSVFind() {
        findBarDidRequestClose(findBar)
    }

    var qaExternalChangeBannerIsVisible: Bool {
        !externalChangeBanner.isHidden && externalBannerHeightConstraint.constant > 0
    }

    var qaExternalChangeActionTitles: (reload: String, keep: String) {
        (externalChangeBanner.qaReloadButtonTitle, externalChangeBanner.qaKeepButtonTitle)
    }

    func qaActivateDontReload() {
        externalChangeBanner.qaActivateKeep()
    }

    func qaActivateExternalReload() {
        externalChangeBanner.qaActivateReload()
    }

    func qaDeliverDocumentError(_ error: Error) {
        session.callbacks.error?(error)
    }
#endif

    func restoreEditorAsPrimaryContent() {
        guard editorView.superview !== primaryContentHost else { return }
        installPrimaryContentView(editorView)
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(undoDocumentEdit(_:)): session.canUndo
        case #selector(redoDocumentEdit(_:)): session.canRedo
        case #selector(findNext(_:)), #selector(findPrevious(_:)):
            session.canAccessSource
                && !isCSVInMemoryPresentation
                && !session.searchQuery.isEmpty
        case #selector(toggleStructure(_:)): canToggleStructure
        default: true
        }
    }

    private func setPresentationMode(
        _ requestedMode: DocumentPresentationMode,
        notifyIntegration: Bool
    ) {
        if notifyIntegration {
            waitingToPrettify = false
            pendingTreeAnchor = nil
        }
        let mode: DocumentPresentationMode = Self.prefersViewMode(for: session.syntaxFileType)
            ? requestedMode : .edit
        if isPrettifyPreviewActive, mode != .edit {
            endPrettifyPreview(focusEditor: false)
        }
        if !session.canAccessSource, mode == .edit {
            header.presentationMode = .view
            NSSound.beep()
            return
        }
        guard mode != presentationMode else {
            header.presentationMode = mode
            refreshChrome()
            if notifyIntegration { presentationModeDidChange?(mode) }
            return
        }

        if presentationMode == .view,
           mode != .view,
           (installedPrimaryContentView as? CSVTableView)?.commitPendingEdit() == false {
            header.presentationMode = presentationMode
            return
        }

        let previousMode = presentationMode
        searchPreviewGeneration &+= 1
        searchPreviewCancellation?.cancel()
        searchPreviewCancellation = nil
        sidebarShowsSearchResults = false
        hasPublishedCSVFindAll = false
        isPublishingCSVFindAll = false
        pendingCSVReplaceCurrent = nil
        isAdvancingAfterCSVReplace = false
        preferredCSVSearchFocusRange = nil
        skipNextCSVSidebarRevealRange = nil
        session.cancelSearchOperation()
        session.focusSearchMatch(nil)
        (installedPrimaryContentView as? CSVTableView)?.clearSearchMatches()
        structureSearchResultsByRange.removeAll(keepingCapacity: true)
        navigationHost.clearResults()
        focusedStructureSearchRange = nil
        if mode == .view { editModeStructureWasVisible = structureIsVisible }
        presentationMode = mode
        header.presentationMode = mode
        findBar.presentation = findBarPresentation
        if !findBar.isHidden {
            findHeightConstraint.constant = findBar.preferredHeight
        }
        if mode != .view { viewSearchOriginRange = nil }

        switch mode {
        case .edit:
            isCSVInMemoryMode = false
            if previousMode == .view, session.syntaxFileType.hasJSONTree {
                jsonRebuildWork?.cancel()
                jsonRebuildWork = nil
                if jsonStructureController.isBuilding {
                    // A whole-file scan must never keep consuming CPU, I/O,
                    // and temporary disk after the user returns to Edit. A
                    // completed unchanged index remains reusable; any edit
                    // invalidates it through the normal revision callback.
                    jsonStructureController.reset()
                    jsonKnownRevision = nil
                    resetJSONSidebarState()
                }
            }
            restoreEditorAsPrimaryContent()
            // The editor is deliberately inactive while a rendered/table
            // View is installed. Refresh its bounded snapshot and byte map so
            // a CSV cell edit or structure-driven change cannot leave stale
            // local-to-global coordinates when Edit becomes active again.
            editorView.reloadPreservingSelection()
            primaryContentHost.isHidden = false
            setStructureVisible(editModeStructureWasVisible)
            let viewport = lastEditorViewport.isEmpty
                ? 0..<min(Int64(VirtualTextEditorView.maximumViewportBytes), session.byteCount)
                : lastEditorViewport
            statusBar.updateByteWindow(viewport, totalByteCount: session.byteCount)
            statusBar.setState("Ready", busy: false)
            view.window?.makeFirstResponder(editorView)
            if let target = pendingEditRevealRange {
                pendingEditRevealRange = nil
                revealPendingRangeInEditor(target)
            }
        case .view:
            if session.syntaxFileType.hasJSONTree ||
                session.syntaxFileType == .xml ||
                session.syntaxFileType == .yaml {
                showStructureFullWorkspace()
                statusBar.showFileBackedView(totalByteCount: session.byteCount)
                if session.syntaxFileType.hasJSONTree {
                    startJSONStructureIfNeeded()
                }
            } else if session.syntaxFileType == .markdown {
                prepareMarkdownPreview()
                primaryContentHost.isHidden = false
                setStructureVisible(false)
                statusBar.showFileBackedView(totalByteCount: session.byteCount)
                view.window?.makeFirstResponder(markdownPreviewView)
            } else if session.syntaxFileType == .csv {
                prepareCSVTable()
                primaryContentHost.isHidden = false
                setStructureVisible(false)
                statusBar.showFileBackedView(totalByteCount: session.byteCount)
                view.window?.makeFirstResponder(csvTableView)
            } else if session.syntaxFileType == .parquet {
                prepareParquetTable()
                primaryContentHost.isHidden = false
                setStructureVisible(false)
                statusBar.showFileBackedView(totalByteCount: session.byteCount)
                parquetTableView.focusTable()
            } else {
                restoreEditorAsPrimaryContent()
                primaryContentHost.isHidden = false
                setStructureVisible(false)
                statusBar.showFileBackedView(totalByteCount: session.byteCount)
            }
        }
        if isCSVViewPresentation, !findBar.isHidden, !findBar.query.isEmpty {
            if !findBar.flushPendingQueryChange() {
                performAutomaticCSVSearch()
            }
        }
        updateSourceHighlights()
        refreshChrome()
        persistRecoveryMetadata()
        if notifyIntegration { presentationModeDidChange?(mode) }
    }

    func currentRecoveryMetadata() -> RecoveryMetadata {
        let windowFrame = view.window?.frame
        let frame = windowFrame.map {
            RecoveryWindowMetadata.Frame(
                x: Double($0.origin.x),
                y: Double($0.origin.y),
                width: Double($0.width),
                height: Double($0.height)
            )
        }
        var values: [String: String] = [
            "delimiter": String(session.delimitedTextDelimiter.rawValue),
            "searchQuery": session.searchQuery,
            "searchRegex": session.searchUsesRegularExpression ? "true" : "false",
            "searchCaseSensitive": session.searchIsCaseSensitive ? "true" : "false",
            "searchWholeWords": session.searchMatchesWholeWords ? "true" : "false",
            "untitled": document?.fileURL == nil ? "true" : "false",
        ]
        if values["searchQuery"]?.isEmpty == true { values.removeValue(forKey: "searchQuery") }
        return RecoveryMetadata(
            window: RecoveryWindowMetadata(
                frame: frame,
                selectionLowerByteOffset: lastSelectionRange.lowerBound,
                selectionUpperByteOffset: lastSelectionRange.upperBound,
                viewportByteOffset: lastEditorViewport.lowerBound,
                presentationMode: String(presentationMode.rawValue),
                structureSidebarVisible: structureIsVisible,
                structureSidebarWidth: Double(preferredStructureWidth)
            ),
            task: RecoveryTaskMetadata(
                displayName: document?.fileURL?.lastPathComponent
                    ?? session.originalSourceURL?.lastPathComponent,
                fileType: session.syntaxFileType.rawValue,
                values: values
            )
        )
    }

    func applyRestoredMetadata(_ metadata: RecoveryMetadata) {
        let restoredQuery = metadata.task?.values["searchQuery"] ?? ""
        let restoredRegex = metadata.task?.values["searchRegex"] == "true"
        let restoredCaseSensitivity = metadata.task?.values["searchCaseSensitive"] == "true"
        let restoredWholeWords = metadata.task?.values["searchWholeWords"] == "true"
        findBar.restoreSearchState(
            query: restoredQuery,
            regularExpression: restoredRegex,
            caseSensitive: restoredCaseSensitivity,
            wholeWords: restoredWholeWords
        )
        if let raw = metadata.task?.values["delimiter"],
           let byte = UInt8(raw),
           let delimiter = DelimitedTextDelimiter(rawValue: byte) {
            session.setDelimitedTextDelimiter(delimiter)
        }
        if !restoredQuery.isEmpty {
            session.configureSearch(
                query: restoredQuery,
                regularExpression: restoredRegex,
                caseSensitive: restoredCaseSensitivity,
                wholeWords: restoredWholeWords
            )
        }
        if let width = metadata.window?.structureSidebarWidth,
           (260...560).contains(width) {
            preferredStructureWidth = CGFloat(width)
        }
        if let raw = metadata.window?.presentationMode.flatMap(Int.init),
           let mode = DocumentPresentationMode(rawValue: raw) {
            setPresentationMode(mode, notifyIntegration: false)
        }
        if metadata.window?.structureSidebarVisible == true, canToggleStructure {
            setStructureVisible(true)
        }
        let selectionLower = min(
            max(0, metadata.window?.selectionLowerByteOffset ?? 0),
            session.byteCount
        )
        let selectionUpper = min(
            max(selectionLower, metadata.window?.selectionUpperByteOffset ?? selectionLower),
            session.byteCount
        )
        let selection = selectionLower..<selectionUpper
        let viewport = min(
            max(0, metadata.window?.viewportByteOffset ?? selectionLower),
            session.byteCount
        )
        lastSelectionRange = selection
        lastEditorViewport = viewport..<viewport
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.editorView.restoreRecoverySelection(selection, viewportByteOffset: viewport)
        }
        persistRecoveryMetadata()
    }

    func persistRecoveryMetadata() {
        session.updateRecoveryMetadata(currentRecoveryMetadata())
    }

    @discardableResult
    func commitPendingPresentationEdit() -> Bool {
        (installedPrimaryContentView as? CSVTableView)?.commitPendingEdit() ?? true
    }

    var canExportCurrentView: Bool {
        guard presentationMode == .view else { return false }
        if let table = installedPrimaryContentView as? CSVTableView {
            return table.canExportCurrentView
        }
        if let table = installedPrimaryContentView as? ParquetTableView {
            return table.canExportCurrentView
        }
        return false
    }

    var canExportCurrentDocumentAsPDF: Bool {
        presentationMode == .view
            && session.syntaxFileType == .markdown
            && session.isSourceTextValidated
            && !documentPDFOutputCoordinator.isBusy
    }

    var canPrintCurrentDocument: Bool {
        (session.syntaxFileType == .plainText
            || (presentationMode == .view && session.syntaxFileType == .markdown))
            && session.isSourceTextValidated
            && !documentPDFOutputCoordinator.isBusy
    }

    var isPreparingDocumentOutput: Bool { documentPDFOutputCoordinator.isBusy }

    var pinnedParquetSourceFileState: ExternalFileState? {
        (installedPrimaryContentView as? ParquetTableView)?.pinnedSourceFileState
    }

    var isExportingCurrentView: Bool {
        if let table = installedPrimaryContentView as? CSVTableView {
            return table.isExporting
        }
        if let table = installedPrimaryContentView as? ParquetTableView {
            return table.isExporting
        }
        return false
    }

    private func refreshExportAvailability() {
        let tableVisible = presentationMode == .view
            && (session.syntaxFileType == .csv || session.syntaxFileType == .parquet)
        let parquetVisible = presentationMode == .view
            && session.syntaxFileType == .parquet
        let unavailableReason: String?
        if let notice = session.readOnlyNotice {
            unavailableReason = notice
        } else if isExportingCurrentView {
            unavailableReason = "An export is already in progress"
        } else {
            unavailableReason = "Finish the current table operation before exporting"
        }
        header.setExportAvailable(
            tableVisible && canExportCurrentView,
            visible: tableVisible,
            unavailableReason: unavailableReason
        )
        header.setReloadAvailable(
            parquetVisible && document?.fileURL != nil && !isExportingCurrentView,
            visible: parquetVisible,
            unavailableReason: isExportingCurrentView
                ? "Finish the current export before reloading"
                : "Reload needs a Parquet file on disk"
        )
    }

    func exportCurrentView() {
        guard presentationMode == .view else {
            NSSound.beep()
            return
        }
        if let table = installedPrimaryContentView as? CSVTableView {
#if LIGHTXT_RUNTIME_QA
            if table.canExportCurrentView, let runtimeQAExportProbe {
                runtimeQAExportProbe()
                return
            }
#endif
            table.exportCurrentView()
        } else if let table = installedPrimaryContentView as? ParquetTableView {
#if LIGHTXT_RUNTIME_QA
            if table.canExportCurrentView, let runtimeQAExportProbe {
                runtimeQAExportProbe()
                return
            }
#endif
            table.exportCurrentView()
        } else {
            NSSound.beep()
        }
    }

    func exportCurrentDocumentAsPDF() {
        guard canExportCurrentDocumentAsPDF,
              let request = currentDocumentPDFRequest() else {
            NSSound.beep()
            return
        }
#if LIGHTXT_RUNTIME_QA
        if let runtimeQAPDFExportProbe {
            runtimeQAPDFExportProbe()
            return
        }
#endif
        documentPDFOutputCoordinator.exportPDF(
            snapshot: request.snapshot,
            kind: request.kind,
            title: request.title,
            suggestedFileName: request.suggestedFileName,
            window: view.window
        )
    }

    func printCurrentDocument() {
        guard canPrintCurrentDocument,
              let request = currentDocumentPDFRequest() else {
            NSSound.beep()
            return
        }
#if LIGHTXT_RUNTIME_QA
        if let runtimeQAPrintProbe {
            runtimeQAPrintProbe()
            return
        }
#endif
        documentPDFOutputCoordinator.print(
            snapshot: request.snapshot,
            kind: request.kind,
            title: request.title,
            window: view.window
        )
    }

    private func currentDocumentPDFRequest() -> (
        snapshot: DocumentSnapshot,
        kind: DocumentPDFSourceKind,
        title: String,
        suggestedFileName: String
    )? {
        let kind: DocumentPDFSourceKind
        switch session.syntaxFileType {
        case .markdown: kind = .markdown
        case .plainText: kind = .plainText
        default: return nil
        }
        do {
            let snapshot = try session.editorSnapshot()
            let title = document?.fileURL?.lastPathComponent
                ?? session.originalSourceURL?.lastPathComponent
                ?? "Untitled"
            let baseName = (title as NSString).deletingPathExtension
            return (
                snapshot,
                kind,
                title,
                (baseName.isEmpty ? "Untitled" : baseName) + ".pdf"
            )
        } catch {
            statusBar.setState(error.localizedDescription, busy: false, isError: true)
            return nil
        }
    }

    func cancelExport() {
        if let table = installedPrimaryContentView as? CSVTableView {
            table.cancelExport()
        } else if let table = installedPrimaryContentView as? ParquetTableView {
            table.cancelExport()
        }
    }

    private func prepareMarkdownPreview() {
        installPrimaryContentView(markdownPreviewView)
        if markdownPreviewView.editorDelegate !== session {
            markdownPreviewView.editorDelegate = session
        } else {
            markdownPreviewView.reloadDocument()
        }
    }

    private func prepareCSVTable() {
        isCSVInMemoryMode = false
        installPrimaryContentView(csvTableView)
        csvTableView.setDelimiter(session.delimitedTextDelimiter, reload: false)
        if csvTableView.editorDelegate !== session {
            csvTableView.editorDelegate = session
        } else {
            csvTableView.reloadDocument()
        }
    }

    private func prepareParquetTable() {
        isCSVInMemoryMode = false
        installPrimaryContentView(parquetTableView)
        guard let url = document?.fileURL else {
            statusBar.setState("Parquet View needs a file on disk.", busy: false, isError: true)
            return
        }
        parquetTableView.load(url: url)
    }

    private func requestLoadCSVInMemory(
        delimiter: DelimitedTextDelimiter,
        firstRowIsHeader: Bool,
        columnNames: [String]
    ) {
        guard presentationMode == .view,
              session.syntaxFileType == .csv,
              !isCSVInMemoryMode,
              let expectedDataRowCount = csvTableView.completedDataRowCount,
              let document,
              let url = document.fileURL else {
            NSSound.beep()
            return
        }
        guard !session.isEdited, !document.isDocumentEdited else {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Save the CSV First"
            alert.informativeText = "The in-memory table is loaded from the file on disk. Save your current changes, then choose Load CSV in Memory again."
            alert.addButton(withTitle: "OK")
            if let window = view.window {
                alert.beginSheetModal(for: window)
            } else {
                alert.runModal()
            }
            return
        }

        if !findBar.isHidden { findBarDidRequestClose(findBar) }
        isCSVInMemoryMode = true
        installPrimaryContentView(parquetTableView)
        primaryContentHost.isHidden = false
        setStructureVisible(false)
        statusBar.showMemoryBackedCSV(totalByteCount: session.byteCount)
        parquetTableView.loadCSVInMemory(
            url: url,
            delimiter: delimiter,
            firstRowIsHeader: firstRowIsHeader,
            columnNames: columnNames,
            expectedDataRowCount: expectedDataRowCount,
            originalURL: session.originalSourceURL
        )
        parquetTableView.focusTable()
        refreshChrome()
    }

    private func returnToFileBackedCSV() {
        guard isCSVInMemoryPresentation else { return }
        isCSVInMemoryMode = false
        prepareCSVTable()
        statusBar.showFileBackedView(totalByteCount: session.byteCount)
        findBar.presentation = findBarPresentation
        view.window?.makeFirstResponder(csvTableView)
        refreshChrome()
    }

    private func handleCSVInMemoryLoadFailure(_ error: Error) {
        guard isCSVInMemoryPresentation else { return }
        isCSVInMemoryMode = false
        prepareCSVTable()
        statusBar.showFileBackedView(totalByteCount: session.byteCount)
        statusBar.setState(error.localizedDescription, busy: false, isError: true)
        refreshChrome()

        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "Couldn’t Load CSV in Memory"
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: "Continue File-Backed")
        if let window = view.window {
            alert.beginSheetModal(for: window)
        } else {
            alert.runModal()
        }
    }

    private func showStructureFullWorkspace() {
        navigationHost.presentation = .fullWorkspace
        primaryContentHost.isHidden = true
        navigationHost.isHidden = false
        structureIsVisible = true
        header.setStructureVisible(true)
        workspaceSplitView.adjustSubviews()
    }

    private func setStructureVisible(_ visible: Bool) {
        guard !primaryContentHost.isHidden else {
            structureIsVisible = true
            navigationHost.isHidden = false
            header.setStructureVisible(true)
            return
        }
        structureIsVisible = visible
        header.setStructureVisible(visible)
        navigationHost.presentation = .sidebar

        if visible {
            navigationHost.isHidden = false
            workspaceSplitView.adjustSubviews()
            positionStructureDivider()
        } else {
            if navigationHost.frame.width >= 220 {
                preferredStructureWidth = min(560, max(260, navigationHost.frame.width))
            }
            navigationHost.isHidden = true
            workspaceSplitView.adjustSubviews()
        }
    }

    private func positionStructureDivider() {
        // Capture the requested width before laying out. AppKit may deliver a
        // resize notification during `layoutSubtreeIfNeeded`; that notification
        // reflects the old divider position and must not overwrite this request.
        let requestedWidth = preferredStructureWidth
        view.layoutSubtreeIfNeeded()
        let available = workspaceSplitView.bounds.width
        guard available > 0, workspaceSplitView.subviews.count > 1 else { return }
        let maximum = max(260, min(560, available - 420))
        let width = min(maximum, max(260, requestedWidth))
        workspaceSplitView.setPosition(
            max(0, available - width - workspaceSplitView.dividerThickness),
            ofDividerAt: 0
        )
    }

    func splitView(
        _ splitView: NSSplitView,
        constrainSplitPosition proposedPosition: CGFloat,
        ofSubviewAt dividerIndex: Int
    ) -> CGFloat {
        guard dividerIndex == 0, !primaryContentHost.isHidden, !navigationHost.isHidden else {
            return proposedPosition
        }
        let available = splitView.bounds.width
        let minimumSidebar: CGFloat = 260
        let maximumSidebar = max(minimumSidebar, min(560, available - 420))
        let proposedSidebar = available - proposedPosition - splitView.dividerThickness
        let constrained = min(maximumSidebar, max(minimumSidebar, proposedSidebar))
        return available - constrained - splitView.dividerThickness
    }

    func splitView(_ splitView: NSSplitView, canCollapseSubview subview: NSView) -> Bool {
        subview === navigationHost
    }

    func splitView(_ splitView: NSSplitView, shouldAdjustSizeOfSubview view: NSView) -> Bool {
        // Window resizing should give/take space from the primary content while
        // preserving the user's chosen outline width. Direct divider dragging
        // remains unconstrained between the minimum and maximum bounds above.
        view === primaryContentHost
    }

    func splitViewDidResizeSubviews(_ notification: Notification) {
        guard structureIsVisible,
              !primaryContentHost.isHidden,
              !navigationHost.isHidden,
              navigationHost.frame.width >= 220 else { return }
        preferredStructureWidth = min(560, max(260, navigationHost.frame.width))
        UserDefaults.standard.set(
            Double(preferredStructureWidth),
            forKey: "LighTxt.StructureSidebarWidth"
        )
    }
}

private final class LighTxtWorkspaceSplitView: NSSplitView {
    override var dividerColor: NSColor {
        LighTxtTheme.resolved(LighTxtTheme.separator, for: effectiveAppearance)
    }
}
