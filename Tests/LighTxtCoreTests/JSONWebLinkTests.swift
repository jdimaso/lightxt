import Foundation
import XCTest
@testable import LighTxt

final class JSONWebLinkTests: XCTestCase {
    func testWebLinksUseUTF16PositionsAndKeepQueryAndFragment() throws {
        let text = "🌿 See https://example.com/a?q=1&b=2#file and http://example.org/b."
        let links = JSONWebLink.links(in: text)
        XCTAssertEqual(links.map { $0.url.absoluteString }, [
            "https://example.com/a?q=1&b=2#file", "http://example.org/b"
        ])
        for link in links {
            XCTAssertEqual((text as NSString).substring(with: link.range), link.url.absoluteString)
            let displayed = try XCTUnwrap(link.inQuotedText(text))
            XCTAssertEqual(("“\(text)”" as NSString).substring(with: displayed.range), link.url.absoluteString)
        }
        let url = "HTTPS://example.org/a?name=%2B%2F+%3D&token=abc!#end."
        XCTAssertEqual(JSONWebLink.links(in: url).first?.url.absoluteString, url)
    }

    func testSkipNonWebDestinations() {
        for text in ["file:///private/tmp/file", "javascript:alert(1)", "x-apple.systempreferences://test",
                     "mailto:a@example.org", "https://", "https:///only-path", "www.example.org"] {
            XCTAssertTrue(JSONWebLink.links(in: text).isEmpty, text)
        }
    }

    func testLongEscapedJSONDestinationIsCompleteOrInactive() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let token = String(repeating: "a", count: 1_024)
        let prefix = #"https:\/\/example.org\/export?q=one\u0026sig="#
        let huge = String(repeating: "b", count: 65_536)
        let json = #"{"export_url":"\#(prefix)\#(token)%2B%2F=","huge":"\#(prefix)\#(huge)"}"#
        try Data(json.utf8).write(to: path)
        let snapshot = try FileBackedPieceTable(opening: path).snapshot()
        let index = try StreamingJSONStructureIndexer.build(snapshot: snapshot, generation: 42)
        let root = try XCTUnwrap(index.children(of: index.documentRoot).nodes.first)
        let children = try index.children(of: root).nodes
        XCTAssertEqual(children.count, 2)
        let preview = try index.preview(for: children[0])
        XCTAssertTrue(preview.valueWasTruncated)
        let link = try XCTUnwrap(preview.webLinks.first?.inQuotedText(String(preview.value.prefix(180))))
        XCTAssertEqual(link.range, NSRange(location: 1, length: 180))
        XCTAssertEqual(link.url.absoluteString, "https://example.org/export?q=one&sig=" + token + "%2B%2F=")
        XCTAssertTrue(try index.preview(for: children[1]).webLinks.isEmpty)
    }
}
