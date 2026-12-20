#if LIGHTXT_RUNTIME_QA
import AppKit
import Darwin
import Foundation

/// Invocation parsed only into the QA-flavoured application build. Normal
/// LighTxt binaries contain neither this type nor the hosted test body.
struct LighTxtWorkflowRuntimeQAInvocation {
    let workspaceURL: URL

    init?(arguments: [String]) {
        guard let flag = arguments.firstIndex(of: "--workflow-runtime-qa"),
              arguments.indices.contains(flag + 1) else { return nil }
        workspaceURL = URL(fileURLWithPath: arguments[flag + 1], isDirectory: true)
            .standardizedFileURL
    }
}

@MainActor
final class LighTxtWorkflowRuntimeQA {
    private enum QAError: Error, LocalizedError {
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .failed(let message): message
            }
        }
    }

    private static var retainedRunner: LighTxtWorkflowRuntimeQA?

    private let invocation: LighTxtWorkflowRuntimeQAInvocation
    private let documentController: LighTxtDocumentController
    private var assertionCount = 0

    static func start(
        invocation: LighTxtWorkflowRuntimeQAInvocation,
        documentController: LighTxtDocumentController
    ) {
        try? Data(String(ProcessInfo.processInfo.processIdentifier).utf8).write(
            to: invocation.workspaceURL.appendingPathComponent("workflow-runtime-qa.pid"),
            options: .atomic
        )
        let runner = LighTxtWorkflowRuntimeQA(
            invocation: invocation,
            documentController: documentController
        )
        retainedRunner = runner
        Task { @MainActor in
            await runner.runAndExit()
        }
    }

    private init(
        invocation: LighTxtWorkflowRuntimeQAInvocation,
        documentController: LighTxtDocumentController
    ) {
        self.invocation = invocation
        self.documentController = documentController
    }

    private func runAndExit() async {
        do {
            try await run()
            let result = "LIGHTXT_WORKFLOW_RUNTIME_QA_PASS assertions=\(assertionCount)\n"
            writeResult(result)
            writeStandardOutput(result)
            Darwin.exit(EXIT_SUCCESS)
        } catch {
            let result = "LIGHTXT_WORKFLOW_RUNTIME_QA_FAIL \(error.localizedDescription)\n"
            writeResult(result)
            writeStandardError(result)
            Darwin.exit(EXIT_FAILURE)
        }
    }

    private func run() async throws {
        let fileManager = FileManager.default
        try fileManager.createDirectory(
            at: invocation.workspaceURL,
            withIntermediateDirectories: true
        )

        // The runner gives this build a distinct bundle identifier. Starting
        // from an empty domain proves replay came from this run's real capture,
        // never from a developer's existing preferences.
        guard let defaultsDomain = Bundle.main.bundleIdentifier,
              defaultsDomain.hasSuffix(".RuntimeQA") else {
            throw QAError.failed("QA build does not have its isolated bundle identifier")
        }
        UserDefaults.standard.removePersistentDomain(forName: defaultsDomain)

        try verifyOpenPanelAndMenuConfiguration()
        try await verifyReadOnlyOpening()
        try await verifyConcurrentConversionOpen()
        try await verifyRecoveryChooser()

        let requestedURLs = try makeFixtures(in: invocation.workspaceURL)
        guard let applicationDelegate = NSApp.delegate as? LighTxtAppDelegate else {
            throw QAError.failed("the production application delegate is not installed")
        }
        applicationDelegate.application(NSApp, open: requestedURLs)
        try await waitUntil("all documents and windows to open") {
            self.documentController.documents.count == requestedURLs.count
                && self.documentController.documents.allSatisfy {
                    $0.windowControllers.first is LighTxtWindowController
                        && $0.windowControllers.first?.window != nil
                }
        }

        let firstDocuments = try documentsByURL(requestedURLs)
        try await verifyJSONNavigation(document: firstDocuments[2])
        try expect(
            Set(firstDocuments.map { ObjectIdentifier($0) }).count == requestedURLs.count,
            "multi-open reused an NSDocument"
        )
        let firstWindows = try firstDocuments.map { document -> NSWindow in
            guard let window = document.windowControllers.first?.window else {
                throw QAError.failed("an opened document has no window")
            }
            return window
        }
        try expect(
            Set(firstWindows.map { ObjectIdentifier($0) }).count == requestedURLs.count,
            "multi-open reused a document window"
        )
        try expect(
            firstDocuments.allSatisfy {
                $0.windowControllers.first is LighTxtWindowController
            },
            "multi-open did not install the production window controller"
        )
        try expect(
            firstWindows.allSatisfy {
                $0.tabbingIdentifier == "app.lightext.LighTxt.document"
                    && $0.tabbingMode == .automatic
            },
            "document windows are not opted into the shared tab group"
        )

        // Normalize any tabs restored by the host preference, make a real tab
        // group, then drive Open in New Window's force-detach branch using the
        // already-open beta URL.
        for window in firstWindows where (window.tabbedWindows?.count ?? 0) > 1 {
            window.moveTabToNewWindow(nil)
        }
        try await waitUntil("the QA windows to start independently") {
            firstWindows.allSatisfy { ($0.tabbedWindows?.count ?? 0) <= 1 }
        }
        firstWindows[0].addTabbedWindow(firstWindows[1], ordered: .above)
        try await waitUntil("the real alpha/beta tab group to form") {
            (firstWindows[1].tabbedWindows?.count ?? 0) == 2
        }
        var forceDetachResult: Bool?
        documentController.qaOpenDocumentsInNewWindows(
            at: [requestedURLs[1]],
            forceSeparateWindow: true
        ) { forceDetachResult = $0 }
        try await waitUntil("Open in New Window to detach the existing tab") {
            forceDetachResult != nil
                && (firstWindows[1].tabbedWindows?.count ?? 0) <= 1
        }
        try expect(forceDetachResult == true, "Open in New Window reported a failure")
        try expect(
            (firstWindows[1].tabbedWindows?.count ?? 0) <= 1,
            "Open in New Window left the document attached as a tab"
        )

        // The forced-detach open above leaves B as the current visit. Deliver
        // the AppKit delegate callback through the real window.delegate wiring;
        // this remains deterministic on test hosts that forbid focus stealing.
        try deliverWindowDidBecomeKey(firstWindows[0])
        try expect(
            documentController.qaCurrentHistoryURL == requestedURLs[0],
            "the real window delegate did not record alpha's activation"
        )
        documentController.activatePreviousLighTxtDocument(nil)
        try expect(
            documentController.qaCurrentHistoryURL == requestedURLs[1],
            "Previous Document selected the wrong history entry"
        )

        documentController.activateNextLighTxtDocument(nil)
        try expect(
            documentController.qaCurrentHistoryURL == requestedURLs[0],
            "Next Document selected the wrong history entry"
        )

        // Cross the production editor error callback and external-file monitor
        // with the same disk revision. They must coalesce into one nonmodal
        // banner; declining that exact revision stays quiet, while a later
        // write receives a new decision. Finish through the public manual
        // Reload command to prove declining does not disable it.
        guard let textWindowController = firstDocuments[0].windowControllers.first
            as? LighTxtWindowController else {
            throw QAError.failed("the text document has no production window controller")
        }
        textWindowController.automaticallyReloadsCleanFiles = false
        let firstExternalText = "alpha external revision one\n"
        try Data(firstExternalText.utf8).write(to: requestedURLs[0], options: .atomic)
        textWindowController.qaDeliverDocumentError(
            LighTxtCoreError.fileChangedExternally(path: requestedURLs[0].path)
        )
        try await waitUntil("one external-change banner for the first revision") {
            textWindowController.qaExternalChangeBannerIsVisible
                && textWindowController.qaExternalChangePresentationCount == 1
        }
        try expect(
            textWindowController.qaExternalChangeActionTitles.reload == "Reload"
                && textWindowController.qaExternalChangeActionTitles.keep == "Don’t Reload",
            "the external-change banner does not offer exact Reload / Don’t Reload actions"
        )
        try expect(
            firstWindows[0].attachedSheet == nil,
            "an external editor error also presented a generic modal sheet"
        )
        textWindowController.qaActivateDontReload()
        try await waitUntil("Don’t Reload to dismiss the first decision") {
            !textWindowController.qaExternalChangeBannerIsVisible
        }
        textWindowController.qaDeliverDocumentError(
            LighTxtCoreError.fileChangedExternally(path: requestedURLs[0].path)
        )
        try await Task.sleep(nanoseconds: 200_000_000)
        try expect(
            !textWindowController.qaExternalChangeBannerIsVisible
                && textWindowController.qaExternalChangePresentationCount == 1,
            "the declined disk revision prompted again during later interaction"
        )
        try expect(
            firstWindows[0].attachedSheet == nil,
            "the declined disk revision fell through to an OK-only error sheet"
        )

        textWindowController.requestReloadFromDisk()
        let firstExpectedReloadedData = Data(firstExternalText.utf8)
        try await waitUntil("manual Reload after declining the first external change") {
            guard firstDocuments[0].session.byteCount
                    == Int64(firstExpectedReloadedData.count) else { return false }
            return (try? firstDocuments[0].session.editorReadBytes(
                in: 0..<Int64(firstExpectedReloadedData.count)
            )) == firstExpectedReloadedData
        }
        try expect(
            firstWindows[0].attachedSheet == nil,
            "manual Reload of a clean document requested redundant confirmation"
        )

        let secondExternalText = "alpha external revision two, with a distinct size\n"
        try Data(secondExternalText.utf8).write(to: requestedURLs[0], options: .atomic)
        textWindowController.qaDeliverDocumentError(
            LighTxtCoreError.fileChangedExternally(path: requestedURLs[0].path)
        )
        try await waitUntil("a later disk revision to present a fresh decision") {
            textWindowController.qaExternalChangeBannerIsVisible
                && textWindowController.qaExternalChangePresentationCount == 2
        }
        try expect(
            firstWindows[0].attachedSheet == nil,
            "the later disk revision presented both a banner and a modal sheet"
        )
        textWindowController.qaActivateExternalReload()
        let expectedReloadedData = Data(secondExternalText.utf8)
        try await waitUntil("the real external-change Reload action") {
            guard firstDocuments[0].session.byteCount == Int64(expectedReloadedData.count) else {
                return false
            }
            return (try? firstDocuments[0].session.editorReadBytes(
                in: 0..<Int64(expectedReloadedData.count)
            )) == expectedReloadedData
        }
        try expect(
            !textWindowController.qaExternalChangeBannerIsVisible
                && firstWindows[0].attachedSheet == nil,
            "the real external-change Reload action left duplicate decision UI"
        )
        textWindowController.automaticallyReloadsCleanFiles = true

        // Parquet deliberately differs from ordinary clean text here: its
        // current table is an explicitly refreshed snapshot, so a disk change
        // must remain visible behind one Reload / Don’t Reload decision even
        // while automatic clean-file reload is enabled globally. Exercise both
        // coalescing paths, decline the exact revision, then route the header's
        // real Reload icon and prove it installs a fresh document session.
        guard let parquetWindowController = firstDocuments[3].windowControllers.first
            as? LighTxtWindowController else {
            throw QAError.failed("the Parquet document has no production window controller")
        }
        try await waitUntil("the sandboxed Parquet table and Reload control to become ready") {
            parquetWindowController.qaIsParquetTableReady
                && parquetWindowController.qaIsReloadControlReady
        }
        parquetWindowController.qaConfigureInactiveResidentPurge(
            minimumDocumentByteCount: 0,
            delay: 0.05
        )
        try deliverWindowDidResignKey(firstWindows[3])
        try await Task.sleep(nanoseconds: 180_000_000)
        try expect(
            parquetWindowController.runtimeQAInactivePurgeAttemptCount == 0
                && !parquetWindowController.qaIsResidentPresentationPurged,
            "an inactive Parquet window discarded its loaded snapshot"
        )
        try deliverWindowDidBecomeKey(firstWindows[3])
        parquetWindowController.automaticallyReloadsCleanFiles = true
        let parquetSessionBeforeDiskChange = firstDocuments[3].session
        let parquetRevision = try Data(contentsOf: requestedURLs[3])
        try parquetRevision.write(to: requestedURLs[3], options: .atomic)
        parquetWindowController.qaDeliverDocumentError(
            LighTxtCoreError.fileChangedExternally(path: requestedURLs[3].path)
        )
        try await waitUntil("one Parquet external-change decision") {
            parquetWindowController.qaExternalChangeBannerIsVisible
                && parquetWindowController.qaExternalChangePresentationCount == 1
        }
        try await Task.sleep(nanoseconds: 200_000_000)
        try expect(
            firstDocuments[3].session === parquetSessionBeforeDiskChange,
            "a clean Parquet disk change silently replaced the loaded session"
        )
        try expect(
            firstWindows[3].attachedSheet == nil,
            "the Parquet disk change also presented a generic modal sheet"
        )
        parquetWindowController.qaActivateDontReload()
        try await waitUntil("Parquet Don’t Reload to dismiss the decision") {
            !parquetWindowController.qaExternalChangeBannerIsVisible
        }
        parquetWindowController.qaDeliverDocumentError(
            LighTxtCoreError.fileChangedExternally(path: requestedURLs[3].path)
        )
        try await Task.sleep(nanoseconds: 200_000_000)
        try expect(
            !parquetWindowController.qaExternalChangeBannerIsVisible
                && parquetWindowController.qaExternalChangePresentationCount == 1,
            "the declined Parquet disk revision prompted again"
        )
        try parquetRevision.write(to: requestedURLs[3], options: .atomic)
        parquetWindowController.qaDeliverDocumentError(
            LighTxtCoreError.fileChangedExternally(path: requestedURLs[3].path)
        )
        try await waitUntil("a later Parquet disk revision to prompt again") {
            parquetWindowController.qaExternalChangeBannerIsVisible
                && parquetWindowController.qaExternalChangePresentationCount == 2
        }
        try expect(
            firstDocuments[3].session === parquetSessionBeforeDiskChange,
            "a later Parquet disk revision replaced the snapshot before consent"
        )
        parquetWindowController.qaActivateDontReload()
        try await waitUntil("the later Parquet decision to be declined") {
            !parquetWindowController.qaExternalChangeBannerIsVisible
        }
        parquetWindowController.qaActivateReloadControl()
        try await waitUntil("the Parquet header Reload to install a fresh session") {
            firstDocuments[3].session !== parquetSessionBeforeDiskChange
                && parquetWindowController.qaIsReloadControlReady
        }
        try expect(
            !parquetWindowController.qaExternalChangeBannerIsVisible
                && firstWindows[3].attachedSheet == nil,
            "the Parquet header Reload left duplicate decision UI"
        )

        // Cross the real CSV header callback and editor export dispatch. The
        // QA-only probe sits immediately before the save-panel entry point so
        // no modal UI is presented, while readiness still comes from the real
        // indexed CSV table.
        guard let csvWindowController = firstDocuments[1].windowControllers.first
            as? LighTxtWindowController else {
            throw QAError.failed("the CSV document has no production window controller")
        }
        var exportInvocationCount = 0
        csvWindowController.qaPrepareCSVExportProbe {
            exportInvocationCount += 1
        }
        try await waitUntil("the real CSV Export header control to become ready") {
            csvWindowController.qaIsExportControlReady
        }
        try expect(exportInvocationCount == 0, "Export routed before the header was activated")
        csvWindowController.qaActivateExportControl()
        try await waitUntil("the CSV Export header action to route") {
            exportInvocationCount == 1
        }
        try await Task.sleep(nanoseconds: 80_000_000)
        try expect(exportInvocationCount == 1, "one Export activation routed more than once")

        // Cross the explicit CSV accelerator from the production file-backed
        // controls into the shared DuckDB table, then unload it again. Core
        // tests exercise the queries; this proves the real window wiring,
        // lifecycle, badge, and return path inside the App Sandbox.
        try await waitUntil("the Load CSV in Memory control to become ready") {
            csvWindowController.qaIsCSVMemoryControlReady
        }
        csvWindowController.qaActivateCSVMemoryControl()
        try await waitUntil("the CSV to materialize in DuckDB memory") {
            csvWindowController.qaIsCSVInMemoryTableReady
        }
        try expect(
            firstWindows[1].attachedSheet == nil,
            "the QA-only CSV memory activation unexpectedly presented a modal sheet"
        )
        csvWindowController.qaReturnToFileBackedCSV()
        try await waitUntil("the file-backed CSV table to return after unloading memory") {
            csvWindowController.qaIsCSVMemoryControlReady
        }

        // CSV View owns an inline Find/Replace surface. A query must publish
        // the complete result set automatically, preserve it while navigating,
        // and route both replacement actions through the document session.
        let originalCSVData = try Data(contentsOf: requestedURLs[1])
        csvWindowController.qaBeginCSVFind(query: "Empire")
        try await waitUntil("CSV Find to publish every match without Find All") {
            csvWindowController.qaCSVFindResultCount == 3
                && csvWindowController.qaCSVSelectedDisplayedRow == 0
        }
        try expect(
            csvWindowController.qaCSVFindSupportsReplace,
            "CSV View did not expose enabled inline Replace controls"
        )
        try expect(
            csvWindowController.qaCSVCollapseAllIsHidden
                && csvWindowController.qaCSVFindResultSubtitles.count == 3
                && csvWindowController.qaCSVFindResultSubtitles[0].hasPrefix("Row 2  ·  Match 1")
                && csvWindowController.qaCSVFindResultSubtitles[1].hasPrefix("Row 3  ·  Match 2")
                && csvWindowController.qaCSVFindResultSubtitles[2].hasPrefix("Row 4  ·  Match 3"),
            "CSV Find Results omitted row metadata or retained the structure-only collapse action"
        )
        guard let firstCSVMatch = csvWindowController.qaCSVFocusedMatchRange else {
            throw QAError.failed("CSV Find did not focus its first result")
        }
        csvWindowController.qaCSVFindNext()
        try await waitUntil("CSV Find Next to retain all results and change focus") {
            guard let focused = csvWindowController.qaCSVFocusedMatchRange else { return false }
            return focused != firstCSVMatch
                && csvWindowController.qaCSVFindResultCount == 3
                && csvWindowController.qaCSVSelectedDisplayedRow == 1
        }
        csvWindowController.qaActivateCSVFindResult(at: 2)
        try await waitUntil("clicking a CSV Find Result to reveal its table row") {
            csvWindowController.qaCSVSelectedDisplayedRow == 2
        }
        guard let replacementTarget = csvWindowController.qaCSVFocusedMatchRange else {
            throw QAError.failed("CSV Find Next lost its focused result")
        }
        var replaceCurrentExpected = originalCSVData
        replaceCurrentExpected.replaceSubrange(
            Int(replacementTarget.lowerBound)..<Int(replacementTarget.upperBound),
            with: Data("Realm".utf8)
        )
        csvWindowController.qaCSVReplaceCurrent(with: "Realm")
        try expect(
            csvWindowController.qaCSVFocusedMatchRange == nil,
            "CSV Replace Current left the inserted text active for a rapid second Replace"
        )
        csvWindowController.qaCSVReplaceCurrent(with: "Realm")
        try await waitUntil("CSV Replace Current to refresh View and remaining results") {
            guard firstDocuments[1].session.byteCount == Int64(replaceCurrentExpected.count),
                  (try? firstDocuments[1].session.editorReadBytes(
                    in: 0..<Int64(replaceCurrentExpected.count)
                  )) == replaceCurrentExpected else { return false }
            return csvWindowController.qaCSVFindResultCount == 2
        }
        csvWindowController.qaCloseCSVFind()
        try await waitUntil("closing CSV Find to remove its results presentation") {
            csvWindowController.qaCSVFindIsClosed
        }
        try expect(
            firstDocuments[1].session.undo(),
            "CSV Replace Current was not undoable"
        )
        try await waitUntil("undoing CSV Replace Current to restore the fixture") {
            guard firstDocuments[1].session.byteCount == Int64(originalCSVData.count) else {
                return false
            }
            return (try? firstDocuments[1].session.editorReadBytes(
                in: 0..<Int64(originalCSVData.count)
            )) == originalCSVData
        }

        csvWindowController.qaBeginCSVFind(query: "Empire")
        try await waitUntil("CSV Find to republish before Replace All") {
            csvWindowController.qaCSVFindResultCount == 3
        }
        let replaceAllExpected = Data(
            String(decoding: originalCSVData, as: UTF8.self)
                .replacingOccurrences(of: "Empire", with: "Realm")
                .utf8
        )
        csvWindowController.qaCSVReplaceAll(with: "Realm")
        try await waitUntil("CSV Replace All to update every occurrence") {
            guard !firstDocuments[1].session.isBulkEditing,
                  firstDocuments[1].session.byteCount == Int64(replaceAllExpected.count),
                  (try? firstDocuments[1].session.editorReadBytes(
                    in: 0..<Int64(replaceAllExpected.count)
                  )) == replaceAllExpected else { return false }
            return csvWindowController.qaCSVFindStatus == "Replaced 3 matches"
                && csvWindowController.qaCSVFindSupportsReplace
        }
        csvWindowController.qaCloseCSVFind()
        try await waitUntil("closing CSV Find after Replace All") {
            csvWindowController.qaCSVFindIsClosed
        }
        try expect(
            firstDocuments[1].session.undo(),
            "CSV Replace All was not one undoable operation"
        )
        try await waitUntil("undoing CSV Replace All to restore the fixture") {
            guard firstDocuments[1].session.byteCount == Int64(originalCSVData.count) else {
                return false
            }
            return (try? firstDocuments[1].session.editorReadBytes(
                in: 0..<Int64(originalCSVData.count)
            )) == originalCSVData
        }

        // Route document output through the real View-mode capability checks.
        // QA probes stop immediately before production presents a save or print
        // panel, keeping this hosted run nonmodal while still crossing the
        // document/window-controller boundary.
        guard let markdownWindowController = firstDocuments[4].windowControllers.first
            as? LighTxtWindowController else {
            throw QAError.failed("the Markdown document has no production window controller")
        }
        var markdownPDFInvocationCount = 0
        var markdownPrintInvocationCount = 0
        markdownWindowController.qaPrepareDocumentOutputProbes(
            exportPDF: { markdownPDFInvocationCount += 1 },
            print: { markdownPrintInvocationCount += 1 }
        )
        try await waitUntil("Markdown View document output to become available") {
            markdownWindowController.qaCanExportCurrentDocumentAsPDF
                && markdownWindowController.qaCanPrintCurrentDocument
        }
        try expect(
            markdownPDFInvocationCount == 0 && markdownPrintInvocationCount == 0,
            "Markdown document output routed before either action was activated"
        )
        markdownWindowController.qaActivatePDFExport()
        markdownWindowController.qaActivatePrint()
        try await waitUntil("Markdown PDF export and Print actions to route") {
            markdownPDFInvocationCount == 1 && markdownPrintInvocationCount == 1
        }
        try await Task.sleep(nanoseconds: 80_000_000)
        try expect(
            markdownPDFInvocationCount == 1 && markdownPrintInvocationCount == 1,
            "one Markdown PDF export or Print activation routed more than once"
        )

        var textPDFInvocationCount = 0
        var textPrintInvocationCount = 0
        textWindowController.qaPrepareDocumentOutputProbes(
            exportPDF: { textPDFInvocationCount += 1 },
            print: { textPrintInvocationCount += 1 }
        )
        try await waitUntil("plain-text printing to become available") {
            textWindowController.qaCanPrintCurrentDocument
        }
        try expect(
            !textWindowController.qaCanExportCurrentDocumentAsPDF,
            "plain-text incorrectly enabled Markdown PDF export"
        )
        textWindowController.qaActivatePDFExport()
        textWindowController.qaActivatePrint()
        try await waitUntil("plain-text Print action to route") {
            textPrintInvocationCount == 1
        }
        try await Task.sleep(nanoseconds: 80_000_000)
        try expect(
            textPDFInvocationCount == 0 && textPrintInvocationCount == 1,
            "plain-text routed an unsupported PDF export or duplicated Print"
        )

        var csvPDFInvocationCount = 0
        var csvPrintInvocationCount = 0
        csvWindowController.qaPrepareDocumentOutputProbes(
            exportPDF: { csvPDFInvocationCount += 1 },
            print: { csvPrintInvocationCount += 1 }
        )
        try expect(
            !csvWindowController.qaCanExportCurrentDocumentAsPDF
                && !csvWindowController.qaCanPrintCurrentDocument,
            "CSV View incorrectly advertised PDF export or Print"
        )
        csvWindowController.qaActivatePDFExport()
        csvWindowController.qaActivatePrint()
        try await Task.sleep(nanoseconds: 80_000_000)
        try expect(
            csvPDFInvocationCount == 0 && csvPrintInvocationCount == 0,
            "CSV View routed unsupported PDF export or Print actions"
        )

        // Inject only the scheduler's size threshold and delay, then observe
        // both the production editor and its installed CSV table enter their
        // purged states after resignation and leave them on reactivation.
        csvWindowController.qaConfigureInactiveResidentPurge(
            minimumDocumentByteCount: 0,
            delay: 0.08
        )
        firstWindows[1].orderOut(nil)
        try deliverWindowDidResignKey(firstWindows[1])
        try await waitUntil("the inactive CSV window to purge its resident presentation") {
            csvWindowController.runtimeQAInactivePurgeAcceptedCount == 1
                && csvWindowController.qaIsResidentPresentationPurged
        }
        try expect(
            csvWindowController.runtimeQAInactivePurgeAttemptCount == 1,
            "inactive purge did not run exactly once"
        )
        try expect(
            csvWindowController.qaIsResidentPresentationPurged,
            "inactive purge did not change the actual editor and CSV table state"
        )
        try deliverWindowDidBecomeKey(firstWindows[1])
        try await waitUntil("the purged CSV window to reactivate its presentation") {
            csvWindowController.runtimeQAResidentReactivationCount == 1
                && !csvWindowController.qaIsResidentPresentationPurged
        }
        try expect(
            csvWindowController.runtimeQAResidentReactivationCount == 1,
            "window activation did not rehydrate the purged presentation exactly once"
        )

        // Exercise the production bookmark capture and the public replay
        // action. Closing every clean document must not erase the last task.
        documentController.captureCurrentTask()
        let originalIdentities = Set(firstDocuments.map { ObjectIdentifier($0) })
        // Simulate process teardown rather than ordinary one-by-one user
        // closes. Remove the complete set first so close notifications cannot
        // replace the captured task with a shrinking subset.
        firstDocuments.forEach { documentController.removeDocument($0) }
        firstDocuments.forEach { $0.close() }
        try await waitUntil("the original task to close") {
            self.documentController.documents.isEmpty
        }

        documentController.reopenLastTask(nil)
        try await waitUntil("Reopen Last Task to recreate every document") {
            self.documentController.documents.count == requestedURLs.count
                && self.documentController.documents.allSatisfy {
                    $0.windowControllers.first is LighTxtWindowController
                        && $0.windowControllers.first?.window != nil
                }
        }
        let replayedDocuments = try documentsByURL(requestedURLs)
        try expect(
            replayedDocuments.allSatisfy { !originalIdentities.contains(ObjectIdentifier($0)) },
            "Reopen Last Task retained an old document instead of recreating it"
        )
        try expect(
            Set(replayedDocuments.compactMap { $0.fileURL?.standardizedFileURL })
                == Set(requestedURLs.map(\.standardizedFileURL)),
            "Reopen Last Task did not restore the complete URL set"
        )
        try expect(
            Set(replayedDocuments.compactMap { $0.windowControllers.first?.window }
                .map { ObjectIdentifier($0) }).count == requestedURLs.count,
            "Reopen Last Task did not restore independent windows"
        )

        replayedDocuments.forEach { $0.close() }
        try await verifyFileSettings()
        UserDefaults.standard.removePersistentDomain(forName: defaultsDomain)
    }

    private func verifyFileSettings() async throws {
        let settings = LighTxtSettings.shared
        let previous = settings.files
        defer {
            settings.files = previous
            RememberedFilePosition.clear()
        }
        settings.files.openIn = .windows
        settings.files.rememberPositions = true
        settings.files.json = .source
        let json = invocation.workspaceURL.appendingPathComponent("file-settings.json")
        try Data(#"{"hello":"world","number":12}"#.utf8).write(to: json)
        func open(_ url: URL) throws -> (LighTxtDocument, LighTxtWindowController, LighTxtEditorViewController) {
            let document = try LighTxtDocument(opening: url, ofType: documentController.typeForContents(of: url), openOptions: .init())
            documentController.addDocument(document)
            document.makeWindowControllers()
            document.showWindows()
            guard let window = document.windowControllers.first as? LighTxtWindowController,
                  let editor = window.window?.contentViewController as? LighTxtEditorViewController else {
                throw QAError.failed("missing window for file settings")
            }
            return (document, window, editor)
        }
        let (source, separate, sourceView) = try open(json)
        try expect(separate.window?.tabbingMode == .disallowed, "separate windows preference was ignored")
        settings.files.json = .prettified
        try expect(!sourceView.qaIsTreePresentation && !sourceView.qaIsPrettifyPreviewActive,
                   "an opening preference replaced a live document")
        source.close()
        settings.files.openIn = .tabs
        let (pretty, tab, preview) = try open(json)
        try expect(tab.window?.tabbingMode == .preferred, "tabs preference was ignored")
        try await waitUntil("prettified JSON by default") {
            preview.qaIsPrettifyPreviewActive && preview.qaPrettifyPreviewText.contains("world")
        }
        pretty.close()

        let log = invocation.workspaceURL.appendingPathComponent("positions.log")
        let lines = String(repeating: "2026-12-20 09.31 INFO background worker completed its scheduled job\n", count: 12_000)
        try Data(lines.utf8).write(to: log)
        settings.files.logs = .follow
        let (tail, window, editor) = try open(log)
        try expect(window.isFollowingEndOfFile, "log did not open in follow mode")
        try await waitUntil("log at EOF") {
            editor.editorView.visibleGlobalByteRange.upperBound >= tail.session.byteCount - 100
        }
        let prior = tail.session
        window.requestReloadFromDisk()
        try await waitUntil("follow through reload") {
            guard tail.session !== prior, window.isFollowingEndOfFile,
                  let fresh = window.window?.contentViewController as? LighTxtEditorViewController else { return false }
            return fresh.editorView.visibleGlobalByteRange.upperBound >= tail.session.byteCount - 100
        }
        guard let active = window.window?.contentViewController as? LighTxtEditorViewController else {
            throw QAError.failed("missing editor after log reload")
        }
        let middle = tail.session.byteCount / 2
        active.editorView.scrollTo(byteRange: middle..<middle, select: false)
        try await waitUntil("log scroll away from EOF") { active.editorView.visibleGlobalByteRange.contains(middle) }
        let saved = active.editorView.visibleGlobalByteRange.lowerBound
        tail.close()
        try expect(RememberedFilePosition.load(for: log) != nil, "closing the window lost its position")
        settings.files.logs = .beginning
        let (resumed, _, resumedEditor) = try open(log)
        try await waitUntil("restored source position") {
            abs(resumedEditor.editorView.visibleGlobalByteRange.lowerBound - saved) < 150
        }
        resumed.close()

        let markdown = invocation.workspaceURL.appendingPathComponent("positions.md")
        let paragraph = "# Measure a section\n\nA very short paragraph of Markdown.\n\n"
        try Data(String(repeating: paragraph, count: 2_000).utf8).write(to: markdown)
        let section = Int64(1_000 * paragraph.utf8.count)
        RememberedFilePosition.markdown(byte: section).save(for: markdown)
        let (notes, _, reader) = try open(markdown)
        try await waitUntil("Markdown position") {
            guard case let .markdown(byte) = reader.readingPosition else { return false }
            return abs(byte - section) <= 2 * paragraph.utf8.count
        }
        notes.close()

        settings.files.json = .tree
        let array = "[" + (0..<500).map(String.init).joined(separator: ",") + "]"
        try Data(array.utf8).write(to: json)
        let offset = Int64(array.prefix(upTo: array.range(of: "310,")!.lowerBound).utf8.count)
        RememberedFilePosition.tree(byte: offset, record: nil).save(for: json)
        let (tree, _, outline) = try open(json)
        try await waitUntil("JSON position beyond the first page") {
            guard outline.qaJSONOutlineReady, case let .tree(byte, _) = outline.readingPosition else { return false }
            return abs(byte - offset) <= 4
        }
        tree.close()

        let jsonLines = invocation.workspaceURL.appendingPathComponent("positions.jsonl")
        let record = "{\"sample\": 2}\n"
        try Data(String(repeating: record, count: 4_000).utf8).write(to: jsonLines)
        RememberedFilePosition.tree(byte: Int64(3_000 * record.utf8.count), record: 3_001).save(for: jsonLines)
        let (records, _, recordView) = try open(jsonLines)
        try await waitUntil("JSON Lines record position") {
            guard case let .tree(_, number) = recordView.readingPosition else { return false }
            return number == 3_001
        }
        records.close()

        let csv = invocation.workspaceURL.appendingPathComponent("positions.csv")
        try Data(("item,count\n" + String(repeating: "sample,12\n", count: 1_000)).utf8).write(to: csv)
        RememberedFilePosition.table(row: 700).save(for: csv)
        let (grid, gridWindow, gridView) = try open(csv)
        try await waitUntil("CSV table scroll position") {
            guard gridWindow.qaIsExportControlReady, case let .table(row) = gridView.readingPosition else { return false }
            return abs(row - 700) <= 1
        }
        grid.close()

        settings.files.yaml = .prettified
        let yaml = invocation.workspaceURL.appendingPathComponent("positions.yaml")
        try Data(("items:\n" + String(repeating: "  - nested: hello\n", count: 4_000)).utf8).write(to: yaml)
        let (sourceYAML, _, yamlPreview) = try open(yaml)
        try await waitUntil("YAML after encoding validation") {
            yamlPreview.qaIsPrettifyPreviewActive && yamlPreview.qaPrettifyPreviewText.contains("nested")
        }
        sourceYAML.close()

        settings.files.rememberPositions = false
        try expect(RememberedFilePosition.load(for: log) == nil, "disabling positions retained a reading location")
    }

    private func verifyReadOnlyOpening() async throws {
        let settings = LighTxtSettings.shared
        let previous = settings.files
        defer { settings.files = previous }
        settings.files.readOnly = true
        let url = invocation.workspaceURL.appendingPathComponent("read-only.csv")
        let copy = invocation.workspaceURL.appendingPathComponent("read-only-copy.csv")
        let bytes = Data("id,name\n1,Empire\n2,Quarry\n".utf8)
        try bytes.write(to: url)
        let type = "public.comma-separated-values-text"
        let document = try LighTxtDocument(opening: url, ofType: type, openOptions: .init())
        documentController.addDocument(document)
        defer { document.close() }
        document.makeWindowControllers()
        document.showWindows()
        guard let controller = document.windowControllers.first as? LighTxtWindowController else {
            throw QAError.failed("missing read-only document window")
        }
        try await waitUntil("read-only CSV export readiness") { controller.qaIsExportControlReady }
        settings.files.readOnly = false
        let initialSession = document.session
        controller.requestReloadFromDisk()
        try await waitUntil("read-only CSV reload") {
            document.session !== initialSession && controller.qaIsExportControlReady
        }
        try expect(document.session.isUserReadOnly, "reload lost the open document's read-only lock")
        controller.qaBeginCSVFind(query: "Empire")
        try await waitUntil("Find in read-only CSV") { controller.qaCSVFindResultCount == 1 }
        try expect(!controller.qaCSVFindSupportsReplace, "read-only Find exposed Replace")

        for operation in [NSDocument.SaveOperationType.saveOperation, .saveAsOperation] {
            var blocked = false
            document.save(to: operation == .saveOperation ? url : copy, ofType: type, for: operation) { error in
                if case .editingLocked? = error as? LighTxtSessionError { blocked = true }
            }
            try expect(blocked, "a read-only document did not reject Save or Save As")
        }
        var copyResult: Result<Void, Error>?
        document.save(to: copy, ofType: type, for: .saveToOperation) { error in
            if let error { copyResult = .failure(error) }
            else { copyResult = .success(()) }
        }
        try await waitUntil("Save a Copy from read-only CSV") { copyResult != nil }
        try copyResult?.get()
        let copyBytes = try Data(contentsOf: copy)
        try expect(copyBytes == bytes && document.session.isReadOnly, "Save a Copy changed the file or lock")
        document.session.setUserReadOnly(false)
        try expect(controller.qaCSVFindSupportsReplace, "unlock did not restore Replace in the existing Find bar")
        controller.qaCloseCSVFind()
    }

    private func verifyOpenPanelAndMenuConfiguration() throws {
        let ordinary = documentController.qaConfiguredOpenPanel(
            openAs: false,
            forceSeparateWindow: false
        )
        let separate = documentController.qaConfiguredOpenPanel(
            openAs: false,
            forceSeparateWindow: true
        )
        let openAs = documentController.qaConfiguredOpenPanel(
            openAs: true,
            forceSeparateWindow: false
        )
        try expect(
            ordinary.title == "Open Files" && ordinary.allowsMultipleSelection,
            "ordinary Open is not configured for multi-selection"
        )
        try expect(
            separate.title == "Open in New Window" && separate.allowsMultipleSelection,
            "Open in New Window is not configured for multi-selection"
        )
        try expect(
            openAs.title == "Open Any File As"
                && !openAs.allowsMultipleSelection
                && openAs.accessoryView is DocumentOpenAsAccessoryView,
            "Open As is not configured as a single-file interpreted open"
        )
        try expect(
            ordinary.canChooseFiles && !ordinary.canChooseDirectories
                && !ordinary.allowedContentTypes.isEmpty
                && openAs.allowedContentTypes.isEmpty,
            "Open panel file/type restrictions regressed"
        )

        guard let fileMenu = LighTxtMenu.qaFileMenu(documentController: documentController),
              let windowMenu = LighTxtMenu.qaWindowMenu(documentController: documentController) else {
            throw QAError.failed("production File or Window menu could not be constructed")
        }
        try expectMenuItem(
            in: fileMenu,
            title: "Open…",
            action: #selector(LighTxtDocumentController.openLighTxtDocument(_:)),
            target: documentController
        )
        try expectMenuItem(
            in: fileMenu,
            title: "Open in New Window…",
            action: #selector(LighTxtDocumentController.openLighTxtDocumentInNewWindow(_:)),
            target: documentController
        )
        try expectMenuItem(
            in: fileMenu,
            title: "Open As…",
            action: #selector(LighTxtDocumentController.openAsLighTxtDocument(_:)),
            target: documentController
        )
        try expectMenuItem(
            in: fileMenu,
            title: "Read-Only",
            action: #selector(LighTxtDocumentController.toggleReadOnly(_:)),
            target: documentController
        )
        try expectMenuItem(
            in: fileMenu,
            title: "Export as PDF…",
            action: #selector(LighTxtDocumentController.exportCurrentDocumentAsPDF(_:)),
            target: documentController
        )
        try expectMenuItem(
            in: fileMenu,
            title: "Print…",
            action: #selector(LighTxtDocumentController.printCurrentDocument(_:)),
            target: documentController
        )
        guard let printItem = fileMenu.items.first(where: { $0.title == "Print…" }) else {
            throw QAError.failed("menu item Print… is missing")
        }
        try expect(
            printItem.keyEquivalent == "p"
                && printItem.keyEquivalentModifierMask == [.command],
            "Print… does not use Command-P"
        )
        let tabCommands: [(String, Selector)] = [
            ("Show Tab Bar", #selector(NSWindow.toggleTabBar(_:))),
            ("Previous Tab", #selector(NSWindow.selectPreviousTab(_:))),
            ("Next Tab", #selector(NSWindow.selectNextTab(_:))),
            ("Move Tab to New Window", #selector(NSWindow.moveTabToNewWindow(_:))),
            ("Merge All Windows", #selector(NSWindow.mergeAllWindows(_:))),
        ]
        for (title, action) in tabCommands {
            try expectMenuItem(in: windowMenu, title: title, action: action, target: nil)
        }
    }

    private func expectMenuItem(
        in menu: NSMenu,
        title: String,
        action: Selector,
        target: AnyObject?
    ) throws {
        guard let item = menu.items.first(where: { $0.title == title }) else {
            throw QAError.failed("menu item \(title) is missing")
        }
        try expect(item.action == action, "menu item \(title) has the wrong selector")
        if let target {
            try expect(item.target === target, "menu item \(title) has the wrong target")
        } else {
            try expect(item.target == nil, "menu item \(title) bypasses the responder chain")
        }
    }

    private func verifyJSONNavigation(document: LighTxtDocument) async throws {
        guard let controller = document.windowControllers.first?.window?.contentViewController as? LighTxtEditorViewController else {
            throw QAError.failed("JSON window is missing its editor controller")
        }
        try await waitUntil("the JSON outline to be ready") { controller.qaJSONOutlineReady }
        if let window = controller.view.window {
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                window.appearance = NSAppearance(named: appearance)
                window.contentView?.layoutSubtreeIfNeeded()
                if let bitmap = controller.view.bitmapImageRepForCachingDisplay(in: controller.view.bounds) {
                    controller.view.cacheDisplay(in: controller.view.bounds, to: bitmap)
                    let image = bitmap.representation(using: .png, properties: [:])
                    try image?.write(to: invocation.workspaceURL.appendingPathComponent("json-workspace-\(appearance.rawValue).png"))
                }
            }
            window.appearance = nil
        }
        let outlineIdentity = controller.qaJSONOutlineIdentity
        controller.qaBeginJSONFind("gamma")
        try await waitUntil("JSON search results") { controller.qaSearchResultCount > 0 }
        let resultCount = controller.qaSearchResultCount
        controller.qaSelectNavigationResults(false)
        try expect(controller.qaJSONOutlineIdentity == outlineIdentity, "search replaced the original JSON outline")
        try expect(controller.qaSearchResultCount == resultCount && !controller.qaShowsSearchResults, "switching to Outline discarded results")
        controller.qaSelectNavigationResults(true)
        controller.qaActivateJSONSearchResult()
        try await waitUntil("JSON match context") { controller.qaShowsJSONSearchContext }
        try expect(controller.qaJSONOutlineIdentity == outlineIdentity, "inspecting a match replaced outline navigation")
        try expect(controller.qaSearchResultCount == resultCount, "inspecting a match discarded the results list")
        let publications = controller.qaSearchResultPublications
        controller.qaRepeatFindAll()
        try await waitUntil("refreshed JSON search results") { controller.qaSearchResultPublications > publications }
        try expect(!controller.qaShowsJSONSearchContext, "new results retained the previous match context")
        controller.qaCloseResultsPane()
        try expect(controller.qaIsTreePresentation && !controller.qaShowsSearchResults, "closing results unexpectedly switched to source")
        controller.qaCloseCSVFind()
    }

    private func makeFixtures(in directory: URL) throws -> [URL] {
        let fixtures: [(String, String)] = [
            ("workflow-alpha.txt", "alpha\nplain text\n"),
            (
                "workflow-beta.csv",
                "name,value\nEmpire,1\nEmpire State,2\nOther,Empire\n"
            ),
            ("workflow-gamma.json", "{\"name\":\"gamma\",\"value\":3}\n"),
        ]
        var urls = try fixtures.map { name, contents in
            let url = directory.appendingPathComponent(name)
            try Data(contents.utf8).write(to: url, options: .atomic)
            return url.standardizedFileURL
        }
        let parquetURL = directory.appendingPathComponent("workflow-delta.parquet")
        guard FileManager.default.fileExists(atPath: parquetURL.path) else {
            throw QAError.failed("missing staged Parquet workflow fixture")
        }
        urls.append(parquetURL.standardizedFileURL)
        let markdownURL = directory.appendingPathComponent("workflow-epsilon.md")
        try Data("# Workflow Markdown\n\nA **rendered** document output fixture.\n".utf8)
            .write(to: markdownURL, options: .atomic)
        urls.append(markdownURL.standardizedFileURL)
        return urls
    }

    private func verifyRecoveryChooser() async throws {
        let root = invocation.workspaceURL.appendingPathComponent("chooser-journals")
        let store = RecoveryStore(rootURL: root)
        let base = invocation.workspaceURL.appendingPathComponent("chooser-base.txt")
        try Data("base".utf8).write(to: base)
        let choices = ["first": "Recover", "second": "Recover", "later": "Keep for Later", "discard": "Discard"]
        var identifiers: [String: UUID] = [:]
        for name in choices.keys.sorted() {
            let journal = try store.createJournal(for: base, metadata: .init(task: .init(displayName: name)))
            let entry = try journal.record(RecoveryPendingEdit(byteRange: 4..<4, replacement: Data(name.utf8)))
            identifiers[name] = entry.identifier
        }
        var chosenCount = 0
        let select = Timer(timeInterval: 0.05, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard let root = NSApp.modalWindow?.contentView else { return }
                func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
                let controls = descendants(root)
                let menus = controls.compactMap { $0 as? NSPopUpButton }
                guard menus.count == choices.count,
                      let apply = controls.compactMap({ $0 as? NSButton }).first(where: { $0.title == "Apply Choices" }) else { return }
                for menu in menus {
                    guard let choice = choices.first(where: { menu.accessibilityLabel() == "Recovery action for " + $0.key }) else { return }
                    menu.selectItem(withTitle: choice.value)
                }
                chosenCount = menus.count
                apply.performClick(nil)
            }
        }
        // The chooser runs AppKit's modal run loop. Bound the probe even if
        // a future UI change removes an expected action or accessibility label.
        let timeout = Timer(timeInterval: 10, repeats: false) { _ in MainActor.assumeIsolated { NSApp.abortModal() } }
        RunLoop.main.add(select, forMode: .modalPanel)
        RunLoop.main.add(timeout, forMode: .modalPanel)
        defer { select.invalidate(); timeout.invalidate() }
        var opened: Bool?
        documentController.offerCrashRecovery(from: store) { opened = $0 }
        try await waitUntil("all recovery chooser decisions") { opened != nil }
        let recovered = documentController.documents.compactMap { $0 as? LighTxtDocument }
        try expect(opened == true && chosenCount == choices.count && recovered.count == 2,
                   "the chooser did not apply all selected recoveries")
        try expect(recovered.filter { $0.fileURL != nil }.count == 1,
                   "two recovered revisions claimed the same writable base file")
        let texts = try recovered.map { document in
            String(decoding: try document.session.editorReadBytes(in: 0..<document.session.byteCount), as: UTF8.self)
        }
        try expect(Set(texts) == ["basefirst", "basesecond"], "recovered document revisions differ")
        recovered.forEach { $0.close() }
        let remaining = try store.recoveryCandidates().map(\.identifier)
        try expect(remaining == [identifiers["later"]!], "the chooser discarded or retained the wrong journal")
    }

    private func verifyConcurrentConversionOpen() async throws {
        let url = invocation.workspaceURL.appendingPathComponent("concurrent-open.txt")
        let expected = String(repeating: "αβ\n", count: 24_000)
        var bytes = Data([0xff, 0xfe])
        bytes.append(expected.data(using: .utf16LittleEndian)!)
        try bytes.write(to: url)
        var documents: [LighTxtDocument] = []
        var openedFlags: [Bool] = []
        var errors: [Error] = []
        for _ in 0..<2 {
            documentController.openDocument(withContentsOf: url, display: false) { document, alreadyOpen, error in
                if let document = document as? LighTxtDocument { documents.append(document) }
                if let error { errors.append(error) }
                openedFlags.append(alreadyOpen)
            }
        }
        try expect(openedFlags.isEmpty, "conversion completed synchronously on the caller's main actor")
        try await waitUntil("both requests for the UTF-16 source") { openedFlags.count == 2 }
        if let error = errors.first { throw error }
        guard let document = documents.first else { throw QAError.failed("missing converted document") }
        defer { document.close() }
        try expect(documents.count == 2 && documents[1] === document && openedFlags == [false, true],
                   "concurrent opens created separate converted documents")
        try expect(document.fileURL == nil && document.session.isSourceTextValidated,
                   "finished UTF-8 conversion lost its working-copy semantics")
        let result = try document.session.editorReadBytes(in: 0..<document.session.byteCount)
        try expect(result == Data(expected.utf8), "the converted file content did not round trip")
    }

    private func documentsByURL(_ requestedURLs: [URL]) throws -> [LighTxtDocument] {
        try requestedURLs.map { requestedURL in
            guard let document = documentController.documents
                .compactMap({ $0 as? LighTxtDocument })
                .first(where: { $0.fileURL?.standardizedFileURL == requestedURL.standardizedFileURL }) else {
                throw QAError.failed("missing document for \(requestedURL.lastPathComponent)")
            }
            return document
        }
    }

    private func deliverWindowDidBecomeKey(_ window: NSWindow) throws {
        guard let delegate = window.delegate else {
            throw QAError.failed("a production document window has no delegate")
        }
        delegate.windowDidBecomeKey?(
            Notification(name: NSWindow.didBecomeKeyNotification, object: window)
        )
    }

    private func deliverWindowDidResignKey(_ window: NSWindow) throws {
        guard let delegate = window.delegate else {
            throw QAError.failed("a production document window has no delegate")
        }
        delegate.windowDidResignKey?(
            Notification(name: NSWindow.didResignKeyNotification, object: window)
        )
    }

    private func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        guard condition() else { throw QAError.failed(message) }
        assertionCount += 1
    }

    private func waitUntil(
        _ description: String,
        timeout: TimeInterval = 12,
        condition: @escaping @MainActor () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else {
                throw QAError.failed("timed out waiting for \(description)")
            }
            try await Task.sleep(nanoseconds: 40_000_000)
        }
    }

    private func writeStandardOutput(_ text: String) {
        FileHandle.standardOutput.write(Data(text.utf8))
        try? FileHandle.standardOutput.synchronize()
    }

    private func writeStandardError(_ text: String) {
        FileHandle.standardError.write(Data(text.utf8))
        try? FileHandle.standardError.synchronize()
    }

    private func writeResult(_ text: String) {
        try? Data(text.utf8).write(
            to: invocation.workspaceURL.appendingPathComponent("workflow-runtime-qa.result"),
            options: .atomic
        )
    }
}
#endif
