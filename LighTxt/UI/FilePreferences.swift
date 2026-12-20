import AppKit
import CryptoKit

/// Defaults for new documents. Changing these never replaces a live document,
/// restarts its indexer or changes the current editing mode.
struct FilePreferences: Codable, Equatable, Sendable {
    enum JSONView: String, Codable, CaseIterable, Sendable { case tree, source, prettified }
    enum RecordsView: String, Codable, CaseIterable, Sendable { case records, source }
    enum TableView: String, Codable, CaseIterable, Sendable { case table, source }
    enum MarkdownView: String, Codable, CaseIterable, Sendable { case preview, source }
    enum YAMLView: String, Codable, CaseIterable, Sendable { case source, prettified }
    enum LogPosition: String, Codable, CaseIterable, Sendable { case beginning, end, follow }
    enum Launch: String, Codable, CaseIterable, Sendable {
        case automatic, restoreSession, home
    }
    enum OpenIn: String, Codable, CaseIterable, Sendable {
        case automatic, tabs, windows

        var tabbingMode: NSWindow.TabbingMode {
            switch self {
            case .automatic: .automatic
            case .tabs: .preferred
            case .windows: .disallowed
            }
        }
    }

    var json: JSONView = .tree
    var jsonLines: RecordsView = .records
    var csv: TableView = .table
    var markdown: MarkdownView = .preview
    var yaml: YAMLView = .source
    var logs: LogPosition = .beginning
    var openIn: OpenIn = .automatic
    var launch: Launch = .automatic
    var rememberPositions = false
    var readOnly = false
}

/// Only offsets are saved. No document bytes, field names, matched text or
/// additional security-scoped bookmarks are needed to resume reading.
enum RememberedFilePosition: Codable, Equatable {
    case source(byte: Int64, horizontal: CGFloat)
    case prettified(byte: Int64, vertical: CGFloat)
    case markdown(byte: Int64)
    case table(row: Int)
    case tree(byte: Int64, record: Int64?)

    private struct Entry: Codable {
        let identity: Data
        let position: RememberedFilePosition
    }

    private static let defaultsKey = "LighTxt.FilePositions.v1"
    private static let capacity = 100

    private static func identity(_ url: URL) -> Data {
        Data(SHA256.hash(data: Data(url.standardizedFileURL.path.utf8)))
    }

    private static func entries(_ defaults: UserDefaults) -> [Entry] {
        guard let data = defaults.data(forKey: defaultsKey),
              data.count <= 64 * 1_024,
              let entries = try? JSONDecoder().decode([Entry].self, from: data),
              entries.count <= capacity else { return [] }
        return entries
    }

    static func load(for url: URL, defaults: UserDefaults = .standard) -> Self? {
        let key = identity(url)
        return entries(defaults).first { $0.identity == key }?.position
    }

    /// Called on close, navigation or quit only. No work on the scroll path.
    func save(for url: URL, defaults: UserDefaults = .standard) {
        let key = Self.identity(url)
        var entries = Self.entries(defaults)
        entries.removeAll { $0.identity == key }
        entries.insert(Entry(identity: key, position: self), at: 0)
        if entries.count > Self.capacity { entries.removeLast() }
        if let data = try? JSONEncoder().encode(entries) {
            defaults.set(data, forKey: Self.defaultsKey)
        }
    }

    static func clear(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: defaultsKey)
    }
}
