import Foundation

/// An HTTP(S) destination and its UTF-16 span in the decoded JSON string.
/// The visible span can be much shorter than a signed download URL.
nonisolated struct JSONWebLink: Sendable, Equatable {
    let url: URL
    let range: NSRange

    private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    static func links(in text: String) -> [JSONWebLink] {
        guard text.contains("://") else { return [] }
        let source = text as NSString
        let full = NSRange(location: 0, length: source.length)
        // For a URL-valued field, preserve the exact spelling. A prose
        // detector may remove trailing punctuation that belongs to the URL.
        if let url = webURL(text) {
            return [JSONWebLink(url: url, range: full)]
        }
        guard let detector else { return [] }
        return detector.matches(in: text, range: full).compactMap { match in
            guard let url = webURL(source.substring(with: match.range)) else { return nil }
            return JSONWebLink(url: url, range: match.range)
        }
    }

    private static func webURL(_ value: String) -> URL? {
        guard value.range(of: "http://", options: [.anchored, .caseInsensitive]) != nil
            || value.range(of: "https://", options: [.anchored, .caseInsensitive]) != nil,
              value.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              value.rangeOfCharacter(from: .controlCharacters) == nil,
              let url = URL(string: value), let host = url.host, !host.isEmpty else { return nil }
        return url
    }

    /// JSON tree and table labels each insert an opening quotation mark.
    func inQuotedText(_ preview: String) -> JSONWebLink? {
        let visible = NSIntersectionRange(range, NSRange(location: 0, length: preview.utf16.count))
        guard visible.length > 0 else { return nil }
        return JSONWebLink(url: url, range: NSRange(location: visible.location + 1, length: visible.length))
    }
}
