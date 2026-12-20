import Foundation
import XCTest
@testable import LighTxt

final class JSONExplorerTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    private func open(_ text: String) throws -> (JSONStructureIndex, JSONStructureNode, URL) {
        let url = directory.appendingPathComponent(UUID().uuidString + ".json")
        try Data(text.utf8).write(to: url)
        let snapshot = try FileBackedPieceTable(opening: url).snapshot()
        let index = try StreamingJSONStructureIndexer.build(snapshot: snapshot, generation: 1)
        let root = try XCTUnwrap(index.children(of: index.documentRoot).nodes.first)
        return (index, root, url)
    }

    func testArrayProjectionShowsNullAndMissingAndPreservesSourceRanges() throws {
        let first = #"{"n\u0061me":null,"items":[{"amount":42}]}"#
        let text = "[" + first + #",{},{"name":"null"},{"name":1,"name":2},true]"#
        let (index, root, _) = try open(text)
        let page = try JSONArrayTablePage(index: index, parent: root, cancellation: CancellationToken())
        let key = Data("name".utf8)
        XCTAssertEqual(page.fields, [key, Data("items".utf8)])
        XCTAssertEqual(page.rows.count, 5)
        XCTAssertEqual(page.rows[0].node.byteRange, 1..<(1 + Int64(first.utf8.count)))
        guard case let .value(null, nullText, _) = page.rows[0].cell(for: key),
              case let .value(string, stringText, _) = page.rows[2].cell(for: key),
              case let .value(items, _, _) = page.rows[0].cell(for: Data("items".utf8)) else {
            return XCTFail("Expected typed values")
        }
        XCTAssertEqual(null.kind, .null)
        XCTAssertEqual(nullText, "null")
        XCTAssertEqual(string.kind, .string)
        XCTAssertEqual(stringText, #""null""#)
        XCTAssertEqual(page.rows[1].cell(for: key), .missing)
        XCTAssertEqual(page.rows[3].cell(for: key), .duplicate)
        XCTAssertEqual(page.rows[4].node.kind, .boolean)
        let nested = try JSONArrayTablePage(index: index, parent: items, cancellation: CancellationToken())
        XCTAssertEqual(nested.fields, [Data("amount".utf8)])
    }

    func testArrayLinksUseCompleteTargetsAndReflectDisplayedEscapes() throws {
        let url = "https://example.org/export/" + String(repeating: "a", count: 600) + "?part=4&token=a%2Fb"
        let source = #"[{"url":"\#(url)"},{"url":"🚀 \"links\"\nhttps:\/\/example.org\/a and https://example.org/b"},"https://example.org/c",{"url":"https://example.org","url":"ignored"}]"#
        let (index, root, _) = try open(source)
        let page = try JSONArrayTablePage(index: index, parent: root, cancellation: CancellationToken())
        let key = Data("url".utf8)
        guard case let .value(_, text, links) = page.rows[0].cell(for: key),
              case let .value(_, escaped, embedded) = page.rows[1].cell(for: key),
              case let .value(_, _, scalar) = page.rows[2].summary else {
            return XCTFail("Missing array URL values")
        }
        let full = try XCTUnwrap(links.first)
        XCTAssertEqual(full.url.absoluteString, url)
        let visible = (text as NSString).substring(with: full.range)
        XCTAssertTrue(url.hasPrefix(visible))
        XCTAssertLessThan(visible.count, url.count)
        XCTAssertEqual(embedded.map { (escaped as NSString).substring(with: $0.range) },
                       ["https://example.org/a", "https://example.org/b"])
        XCTAssertEqual(scalar.first?.url.absoluteString, "https://example.org/c")
        XCTAssertEqual(page.rows[3].cell(for: key), .duplicate)
    }

    func testContinuationPreservesSelectionAndEscapedUnicodeIdentity() throws {
        let object = #"{"é":1,"e\u0301":2}"#
        let (index, root, _) = try open("[" + String(repeating: object + ",", count: 64) + #"{"other":0}]"#)
        let page = try JSONArrayTablePage(index: index, parent: root, cancellation: CancellationToken())
        XCTAssertEqual(page.fields.count, 2)
        XCTAssertEqual(page.rows.count, 64)
        let later = try JSONArrayTablePage(
            index: index, parent: root, cursor: XCTUnwrap(page.nextCursor),
            keeping: page.fields, cancellation: CancellationToken()
        )
        XCTAssertEqual(later.firstOrdinal, 64)
        XCTAssertEqual(later.fields, page.fields + [Data("other".utf8)])
        XCTAssertEqual(later.rows[0].cell(for: page.fields[0]), .missing)
        XCTAssertNil(later.nextCursor)
        let token = CancellationToken()
        token.cancel()
        XCTAssertThrowsError(try JSONArrayTablePage(index: index, parent: root, cancellation: token)) {
            XCTAssertTrue($0 is CancellationError)
        }
    }

    func testWideRowsAndLongKeysAreNeverReportedAsMissingOrSilentlyMerged() throws {
        let fields = (0..<70).map { "\"k\($0)\":0" }.joined(separator: ",")
        let long = String(repeating: "k", count: 300)
        let text = "[{\(fields)},{\"\(long)\":1}]"
        let (index, root, _) = try open(text)
        let key = Data("k69".utf8)
        let page = try JSONArrayTablePage(
            index: index, parent: root, keeping: [key], cancellation: CancellationToken()
        )
        XCTAssertTrue(page.limited)
        XCTAssertEqual(page.fields.count, JSONArrayTablePage.fieldLimit)
        XCTAssertEqual(page.rows[0].cell(for: key), .unknown)
        XCTAssertEqual(page.rows[1].cell(for: key), .unknown)
        let members = try JSONArrayTablePage(
            index: index, parent: page.rows[0].node, cancellation: CancellationToken()
        )
        let final = try JSONArrayTablePage(
            index: index, parent: page.rows[0].node,
            cursor: XCTUnwrap(members.nextCursor), cancellation: CancellationToken()
        )
        XCTAssertEqual(final.rows.last?.label, #""k69""#)
    }

    func testExportPinsSelectedRevisionAndReopensExactMultiChunkJSON() throws {
        let value = "{\"number\":1.2300e+2,\r\n \"s\":\"\\u0061" + String(repeating: "🚀", count: 300_000) + "\"}"
        let (index, root, source) = try open("{\"before\":1,\"target\": \(value) ,\"after\":2}")
        let node = try index.children(of: root).nodes[1]
        let export = try JSONValueExport(index: index, node: node, sourceURL: source)
        _ = try index.purgeResidentMemory()
        index.close()
        let target = directory.appendingPathComponent("value.json")
        try export.write(to: target, expectedDestination: nil, cancellation: CancellationToken())
        XCTAssertEqual(try Data(contentsOf: target), Data(value.utf8))
        let reopened = try StreamingJSONStructureIndexer.build(
            snapshot: FileBackedPieceTable(opening: target).snapshot(), generation: 2
        )
        XCTAssertEqual(reopened.diagnosticCount, 0)
        XCTAssertEqual(try reopened.children(of: reopened.documentRoot).nodes.first?.childCount, 2)
    }

    func testExportUsesOriginalUnsavedStringSpellingAndCancelsBeforePublication() throws {
        let source = directory.appendingPathComponent("source.json")
        try Data(#"["old"]"#.utf8).write(to: source)
        let table = try FileBackedPieceTable(opening: source)
        let value = #""\u0061\n\"b\"""#
        try table.replace(byteRange: 1..<6, withUTF8: value)
        let index = try StreamingJSONStructureIndexer.build(snapshot: table.snapshot(), generation: 1)
        let array = try XCTUnwrap(index.children(of: index.documentRoot).nodes.first)
        let string = try XCTUnwrap(index.children(of: array).nodes.first)
        let export = try JSONValueExport(index: index, node: string, sourceURL: source)
        try table.replace(byteRange: string.byteRange, withUTF8: "false")
        _ = try index.purgeResidentMemory()
        index.close()
        let target = directory.appendingPathComponent("scalar.json")
        let token = CancellationToken()
        XCTAssertThrowsError(try export.write(to: target, expectedDestination: nil, cancellation: token) {
            XCTAssertEqual($0.bytesWritten, $0.totalBytes)
            token.cancel()
        }) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        try export.write(to: target, expectedDestination: nil, cancellation: CancellationToken())
        XCTAssertEqual(try Data(contentsOf: target), Data(value.utf8))
    }

    func testExportCancellationAndDestinationConflictLeaveOriginalIntact() throws {
        let (index, root, source) = try open("[\"" + String(repeating: "a", count: 1_300_000) + "\"]")
        let export = try JSONValueExport(index: index, node: root, sourceURL: source)
        let existing = Data("keep".utf8)
        let destination = directory.appendingPathComponent("existing.json")
        try existing.write(to: destination)
        let expected = try TabularExportSink.expectedDestination(at: destination)
        let token = CancellationToken()
        XCTAssertThrowsError(
            try export.write(to: destination, expectedDestination: expected, cancellation: token) { _ in token.cancel() }
        ) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(try Data(contentsOf: destination), existing)
        let replacement = Data("concurrent change".utf8)
        XCTAssertThrowsError(
            try export.write(to: destination, expectedDestination: expected, cancellation: CancellationToken()) { _ in
                try? replacement.write(to: destination, options: .atomic)
            }
        )
        XCTAssertEqual(try Data(contentsOf: destination), replacement)
        XCTAssertThrowsError(try export.write(
            to: source, expectedDestination: TabularExportSink.expectedDestination(at: source),
            cancellation: CancellationToken()
        ))
        let alias = directory.appendingPathComponent("alias.json")
        try FileManager.default.linkItem(at: source, to: alias)
        XCTAssertThrowsError(try export.write(
            to: alias, expectedDestination: TabularExportSink.expectedDestination(at: alias),
            cancellation: CancellationToken()
        )) { XCTAssertEqual($0 as? LighTxtCoreError, .copyDestinationMatchesDocument) }
        XCTAssertThrowsError(try JSONValueExport(index: index, node: index.documentRoot, sourceURL: source))
        let (foreign, _, _) = try open("{}")
        XCTAssertThrowsError(try JSONValueExport(index: foreign, node: root, sourceURL: source))
    }
}
