import Foundation
import Testing
@testable import LighTxt

@Suite("Tabular export")
struct TabularExportTests {
    @Test("Duplicate JSON keys keep both values and preserve existing suffixed names")
    func duplicateJSONKeys() throws {
        let url = temporaryURL(extension: "jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        let sink = try TabularExportSink(targetURL: url, format: .jsonLines,
                                        headers: ["id", "id", "id_2"], expectedDestination: nil)
        try sink.append(row: ["first", "second", "third"])
        try sink.finish()
        let values = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: String])
        #expect(values == ["id": "first", "id_3": "second", "id_2": "third"])
    }

    @Test("Parquet uses its dedicated atomic writer")
    func parquetRequiresDedicatedWriter() throws {
        let url = temporaryURL(extension: "parquet")
        #expect(throws: TabularExportError.formatRequiresDedicatedWriter(.parquet)) {
            _ = try TabularExportSink(
                targetURL: url,
                format: .parquet,
                headers: nil,
                expectedDestination: nil
            )
        }
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test("CSV, TSV, and pipe rows are escaped incrementally")
    func delimitedFormats() throws {
        for (format, expected) in [
            (TabularExportFormat.csv, "a,b\n\"x,y\",\"quote\"\"here\"\n"),
            (.tsv, "a\tb\nx,y\t\"quote\"\"here\"\n"),
            (.pipe, "a|b\nx,y|\"quote\"\"here\"\n"),
        ] {
            let url = temporaryURL(extension: format.preferredPathExtension)
            defer { try? FileManager.default.removeItem(at: url) }
            let sink = try TabularExportSink(
                targetURL: url,
                format: format,
                headers: ["a", "b"],
                expectedDestination: nil
            )
            try sink.append(row: ["x,y", "quote\"here"])
            try sink.finish()
            #expect(try String(contentsOf: url, encoding: .utf8) == expected)
        }
    }

    @Test("JSON Lines preserves null and escapes keys and values")
    func jsonLines() throws {
        let url = temporaryURL(extension: "jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        let sink = try TabularExportSink(
            targetURL: url,
            format: .jsonLines,
            headers: ["na\"me", "value"],
            expectedDestination: nil
        )
        try sink.append(row: ["line\nvalue", nil])
        try sink.finish()
        let object = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        )
        #expect(object["na\"me"] as? String == "line\nvalue")
        #expect(object["value"] is NSNull)
    }

    @Test("Short writes, interruptions and large direct writes preserve byte order")
    func shortWrites() throws {
        var result = Data()
        var interrupt = true
        let output = BufferedExportWriter(descriptor: -1, path: "test") { _, ptr, count in
            if interrupt {
                interrupt = false
                errno = EINTR
                return -1
            }
            let written = min(137, count)
            result.append(ptr.assumingMemoryBound(to: UInt8.self), count: written)
            return written
        }
        let bytes = Data(repeating: 0x42, count: 65_537)
        try output.writeByte(65)
        try bytes.withUnsafeBytes { try output.write($0) }
        try output.writeByte(67)
        try output.flush()
        #expect(result == Data([65]) + bytes + Data([67]))
        let stalled = BufferedExportWriter(descriptor: -1, path: "test") { _, _, _ in 0 }
        try stalled.writeByte(0)
        #expect(throws: LighTxtCoreError.self) { try stalled.flush() }
    }

    @Test("Delimited exports straddle the buffer boundary without dropping escaped bytes")
    func bufferedRows() throws {
        let url = temporaryURL(extension: "csv")
        defer { try? FileManager.default.removeItem(at: url) }
        let sink = try TabularExportSink(targetURL: url, format: .csv, headers: nil, expectedDestination: nil)
        let prefix = String(repeating: "a", count: 65_533)
        let tail = String(repeating: "🌿", count: 32_768)
        try sink.append(row: [prefix, "\"\n" + tail])
        try sink.finish()
        #expect(try String(contentsOf: url, encoding: .utf8) == prefix + ",\"\"\"\n" + tail + "\"\n")
        let token = CancellationToken()
        let other = try TabularExportSink(targetURL: url, format: .csv, headers: nil,
                                         expectedDestination: TabularExportSink.expectedDestination(at: url))
        try other.append(row: [tail])
        token.cancel()
        #expect(throws: CancellationError.self) { try other.finish(isCancelled: { token.isCancelled }) }
        #expect(try String(contentsOf: url, encoding: .utf8).hasPrefix(prefix))
    }

    @Test("Exports reject the source pathname, symlink and hard link")
    func protectsOriginal() throws {
        let source = temporaryURL(extension: "csv")
        let symlink = temporaryURL(extension: "tsv")
        let hardlink = temporaryURL(extension: "csv")
        let manager = FileManager.default
        defer { for file in [source, symlink, hardlink] { try? manager.removeItem(at: file) } }
        try Data("intact".utf8).write(to: source)
        try manager.createSymbolicLink(at: symlink, withDestinationURL: source)
        try manager.linkItem(at: source, to: hardlink)
        for candidate in [source, symlink, hardlink] {
            let fingerprint = try TabularExportSink.expectedDestination(at: candidate)
            #expect(throws: LighTxtCoreError.copyDestinationMatchesDocument) {
                try TabularExportSink.validateDestination(candidate, expected: fingerprint, originalURL: source)
            }
        }
        try TabularExportSink.validateDestination(temporaryURL(extension: "csv"), expected: nil, originalURL: source)
        #expect(try String(contentsOf: source, encoding: .utf8) == "intact")
    }

    @Test("Cancel never publishes a partial destination")
    func cancellationIsAtomic() throws {
        let url = temporaryURL(extension: "csv")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("original".utf8).write(to: url)
        let expected = try TabularExportSink.expectedDestination(at: url)
        let sink = try TabularExportSink(
            targetURL: url,
            format: .csv,
            headers: nil,
            expectedDestination: expected
        )
        try sink.append(row: ["partial"])
        sink.cancel()
        #expect(try String(contentsOf: url, encoding: .utf8) == "original")
    }

    private func temporaryURL(extension pathExtension: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("LighTxt-export-test-\(UUID().uuidString)")
            .appendingPathExtension(pathExtension)
    }
}
