#if LIGHTXT_STANDALONE_DOCUMENT_SEARCH_QA
import AppKit
import Foundation

@main
@MainActor
struct DocumentSearchControllerRuntimeQA {
    static func main() throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "LighTxt-document-search-QA-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: directory) }

        let url = directory.appendingPathComponent("many-matches.csv")
        let record = "needle\n"
        let matchCount = 250
        try Data(String(repeating: record, count: matchCount).utf8).write(to: url)
        let table = try FileBackedPieceTable(opening: url)
        defer { table.close() }
        let controller = DocumentSearchController { table }

        let bounded = try findAll(
            controller: controller,
            retainedLimit: 100,
            scanMatchLimit: 100
        )
        try expect(bounded.totalMatches == 100, "bounded search did not stop at 100 matches")
        try expect(bounded.retainedMatches.count == 100, "bounded search did not retain its first 100 matches")
        try expect(bounded.retainedLimitReached, "bounded search did not report its intentionally partial result")
        try expect(!bounded.isComplete, "bounded search incorrectly reported a complete-file count")
        try expect(
            bounded.retainedMatches.map(\.byteRange) == expectedRanges(count: 100),
            "bounded search did not return the first 100 matches in file order"
        )

        let exhaustive = try findAll(
            controller: controller,
            retainedLimit: 100,
            scanMatchLimit: nil
        )
        try expect(exhaustive.totalMatches == matchCount, "exhaustive search did not report the exact total")
        try expect(exhaustive.retainedMatches.count == 100, "exhaustive search ignored its retained-result limit")
        try expect(exhaustive.retainedLimitReached, "exhaustive search did not report truncated retained results")
        try expect(exhaustive.isComplete, "exhaustive search did not report completion")
        try expect(
            exhaustive.retainedMatches.map(\.byteRange) == expectedRanges(count: 100),
            "exhaustive search did not retain the first matches in file order"
        )

        try checkNavigation()
        try checkHighlighting(directory: directory)
        try checkPreferences()
        print(
            "Document search controller QA passed: bounded search stops after the first 100 "
                + "matches, exhaustive search reports the exact 250-match total, navigation "
                + "respects wrapping, history is opt-in and highlights stay local on a 24 GiB file."
        )
    }

    private static func checkNavigation() throws {
        let table = FileBackedPieceTable(empty: .init())
        defer { table.close() }
        let controller = DocumentSearchController { table }
        func find(
            _ query: String,
            from start: Int64,
            backwards: Bool = false,
            regex: Bool = true,
            continuing: Bool = false,
            wrap: Bool = true,
            options: SearchOptions = .init()
        ) throws -> Range<Int64>? {
            var outcome: Result<SearchMatch?, Error>?
            controller.findOne(
                query: query,
                regularExpression: regex,
                from: start,
                backwards: backwards,
                skippingEmptyMatchAtOrigin: continuing,
                wrapAround: wrap,
                options: options
            ) { outcome = $0 }
            try wait(until: { outcome != nil }, failure: "find-one completion was not delivered")
            return try outcome?.get()?.byteRange
        }

        try table.insert(utf8: "needle", at: 0)
        for regex in [false, true] {
            let wrapped = try find("needle", from: 3, regex: regex)
            try expect(wrapped == 0..<6, "wrapped search missed a match spanning the caret")
            let forward = try find("needle", from: 3, regex: regex, wrap: false)
            let backward = try find("needle", from: 3, backwards: true, regex: regex, wrap: false)
            let ordinary = try find("needle", from: 0, regex: regex, wrap: false)
            try expect(forward == nil && backward == nil, "non-wrapping search crossed an endpoint")
            try expect(ordinary == 0..<6, "non-wrapping search missed an in-bounds match")
        }

        try table.replace(byteRange: 0..<6, with: Data("😀a".utf8))
        let empty = "(?=.|$)"
        for (from, backwards, expected): (Int64, Bool, Int64) in [
            (0, false, 4), (4, false, 5), (5, false, 0),
            (0, true, 5), (5, true, 4), (4, true, 0)
        ] {
            let match = try find(empty, from: from, backwards: backwards, continuing: true)
            try expect(match == expected..<expected, "zero-width search failed from byte \(from)")
        }
        let pastEnd = try find(empty, from: 5, continuing: true, wrap: false)
        let pastStart = try find(empty, from: 0, backwards: true, continuing: true, wrap: false)
        try expect(pastEnd == nil && pastStart == nil, "zero-width regex wrapped despite preference")

        let source = String(repeating: "€", count: 1_400_000) + "XY"
        try table.replace(byteRange: 0..<5, with: Data(source.utf8))
        let options = SearchOptions(
            regexChunkByteCount: 128 << 10,
            regexContextByteCount: 0,
            maximumRegexWindowByteCount: 256 << 10,
            maximumExactRegexDocumentByteCount: 0
        )
        let last = try find("Y", from: table.byteCount, backwards: true, options: options)
        try expect(last == (table.byteCount - 1)..<table.byteCount, "reverse regex split a UTF-8 scalar")
    }

    private static func checkHighlighting(directory: URL) throws {
        let url = directory.appendingPathComponent("highlights.txt")
        let base: Int64 = 24 << 30
        try Data().write(to: url)
        let file = try FileHandle(forWritingTo: url)
        // Sparse file. Only a small suffix is physically materialized.
        try file.seek(toOffset: UInt64(base))
        try file.write(contentsOf: Data(" Needle needle needleX ".utf8))
        try file.write(contentsOf: Data(String(repeating: "x ", count: 6_000).utf8))
        try file.close()
        let table = try FileBackedPieceTable(opening: url)
        defer { table.close() }
        let controller = DocumentSearchController { table }
        var stale = false
        controller.findVisible(pattern: .literal("unused"), in: 0..<5, options: .init()) { _ in stale = true }
        var results: [Range<Int64>]?
        controller.findVisible(
            pattern: .literal("needle"), in: (base + 3)..<(base + 22),
            options: .init(caseSensitive: false, matchesWholeWords: true)
        ) { results = $0 }
        try wait(until: { results != nil }, failure: "Highlight search read beyond its visible region")
        try expect(!stale, "A superseded highlight request was published")
        try expect(results == [(base + 1)..<(base + 7), (base + 8)..<(base + 14)], "Incorrect visible word highlights")
        results = nil
        controller.findVisible(
            pattern: .regularExpression("n[e]{2}dle"), in: (base + 3)..<(base + 10),
            options: .init(caseSensitive: false)
        ) { results = $0 }
        try wait(until: { results != nil }, failure: "Visible regex highlights were not delivered")
        try expect(results?.count == 2, "Regex edge context dropped a visible match")
        results = nil
        controller.findVisible(pattern: .literal("x"), in: base..<table.byteCount, options: .init()) { results = $0 }
        try wait(until: { results != nil }, failure: "Dense highlights were not delivered")
        try expect(results?.count == 4_096, "Dense temporary highlight storage was not bounded")
    }

    private static func checkPreferences() throws {
        let name = "LighTxt.search.qa.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: name) else { throw QAError.failed("No isolated preferences") }
        defer { defaults.removePersistentDomain(forName: name) }
        var preferences = SearchPreferences()
        let previous = SearchPreferences.Options(regularExpression: true, caseSensitive: true, wholeWords: true)
        preferences.remember(previous, in: defaults)
        SearchHistory.record("private", preferences: preferences, in: defaults)
        try expect(preferences.initialOptions(in: defaults) == .init(), "Saved options without consent")
        try expect(SearchHistory.entries(in: defaults).isEmpty, "Saved history without consent")
        preferences.rememberHistory = true
        preferences.rememberOptions = true
        preferences.remember(previous, in: defaults)
        let active = preferences.initialOptions(in: defaults)
        try expect(active.regularExpression && active.caseSensitive && !active.wholeWords, "Regex allowed whole words")
        for index in 0..<12 {
            SearchHistory.record("item \(index)", preferences: preferences, in: defaults)
        }
        SearchHistory.record("item 8", preferences: preferences, in: defaults)
        SearchHistory.record(String(repeating: "é", count: 513), preferences: preferences, in: defaults)
        let history = SearchHistory.entries(in: defaults)
        try expect(history.count == 8 && Set(history).count == 8 && history.first == "item 8", "Recents limits failed")
        let disabled = SearchPreferences(caseSensitive: true)
        disabled.applyChanges(from: preferences, in: defaults)
        try expect(SearchHistory.entries(in: defaults).isEmpty, "Disabling history did not clear it")
        try expect(!preferences.initialOptions(in: defaults).regularExpression, "Remembered stale options")
        try expect(disabled.initialOptions(in: defaults).caseSensitive, "Case default was ignored")
    }

    private static func findAll(
        controller: DocumentSearchController,
        retainedLimit: Int,
        scanMatchLimit: Int?
    ) throws -> SearchSummary {
        var outcome: Result<SearchSummary, Error>?
        controller.findAll(
            query: "needle",
            regularExpression: false,
            retainedLimit: retainedLimit,
            scanMatchLimit: scanMatchLimit
        ) { outcome = $0 }

        try wait(
            until: { outcome != nil },
            failure: "find-all completion was not delivered"
        )
        switch outcome {
        case let .success(summary):
            return summary
        case let .failure(error):
            throw error
        case nil:
            throw QAError.failed("find-all completion disappeared")
        }
    }

    private static func expectedRanges(count: Int) -> [Range<Int64>] {
        (0..<count).map { index in
            let start = Int64(index * 7)
            return start..<(start + 6)
        }
    }

    private static func expect(_ condition: @autoclosure () -> Bool, _ failure: String) throws {
        guard condition() else { throw QAError.failed(failure) }
    }

    private static func wait(
        until condition: () -> Bool,
        timeout: TimeInterval = 5,
        failure: String
    ) throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.005))
        }
        guard condition() else { throw QAError.failed(failure) }
    }

    private enum QAError: Error, LocalizedError {
        case failed(String)

        var errorDescription: String? {
            switch self {
            case let .failed(message): message
            }
        }
    }
}
#endif
