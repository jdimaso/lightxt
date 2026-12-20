import Foundation
import Combine

extension Notification.Name {
    static let lighTxtEditorDidChange = Self("LighTxt.EditorDidChange")
    static let lighTxtTablesDidChange = Self("LighTxt.TablesDidChange")
    static let lighTxtFilesDidChange = Self("LighTxt.FilesDidChange")
    static let lighTxtSearchDidChange = Self("LighTxt.SearchDidChange")
    static let lighTxtDensityDidChange = Self("LighTxt.DensityDidChange")
}

enum InterfaceDensity: String, Codable, CaseIterable {
    case compact, standard, comfortable

    var headerHeight: CGFloat {
        switch self {
        case .compact: 50
        case .standard: 60
        case .comfortable: 72
        }
    }

    var statusHeight: CGFloat {
        switch self {
        case .compact: 24
        case .standard: 27
        case .comfortable: 34
        }
    }
}

/// Read the small preference groups once. Rendering and scrolling use the
/// in-memory values. Changes only notify the views that use that group.
@MainActor
final class LighTxtSettings: ObservableObject {
    static let shared = LighTxtSettings(defaults: .standard)
    private let defaults: UserDefaults

    @Published var editor: EditorPreferences {
        didSet {
            guard oldValue != editor else { return }
            save(editor, key: "editor", notification: .lighTxtEditorDidChange)
        }
    }

    @Published var tables: TablePreferences {
        didSet {
            guard oldValue != tables else { return }
            save(tables, key: "tables", notification: .lighTxtTablesDidChange)
        }
    }

    @Published var files: FilePreferences {
        didSet {
            guard oldValue != files else { return }
            save(files, key: "files", notification: .lighTxtFilesDidChange)
        }
    }

    @Published var search: SearchPreferences {
        didSet {
            guard oldValue != search else { return }
            search.applyChanges(from: oldValue, in: defaults)
            save(search, key: "search", notification: .lighTxtSearchDidChange)
        }
    }

    @Published var density: InterfaceDensity {
        didSet {
            guard oldValue != density else { return }
            save(density, key: "density", notification: .lighTxtDensityDidChange)
        }
    }

    init(defaults: UserDefaults) {
        self.defaults = defaults
        func read<T: Decodable>(_ key: String, or fallback: T) -> T {
            guard let data = defaults.data(forKey: "LighTxt.settings.\(key)") else { return fallback }
            return (try? JSONDecoder().decode(T.self, from: data)) ?? fallback
        }
        editor = read("editor", or: EditorPreferences())
        tables = read("tables", or: TablePreferences())
        search = read("search", or: SearchPreferences())
        files = read("files", or: FilePreferences())
        density = read("density", or: .standard)
    }

    private func save<T: Encodable>(_ value: T, key: String, notification: Notification.Name) {
        if let data = try? JSONEncoder().encode(value) {
            defaults.set(data, forKey: "LighTxt.settings.\(key)")
        }
        NotificationCenter.default.post(name: notification, object: self)
    }
}
