import Foundation

struct SearchPreferences: Codable, Equatable, Sendable {
    var rememberOptions = false
    var caseSensitive = false
    var wrapAround = true
    var highlightVisibleMatches = false
    var useSelection = false
    var rememberHistory = false

    struct Options: Equatable {
        var regularExpression = false
        var caseSensitive = false
        var wholeWords = false
    }

    private static let lastOptionsKey = "LighTxt.Search.LastOptions"

    func initialOptions(in defaults: UserDefaults = .standard) -> Options {
        guard rememberOptions,
              let saved = defaults.dictionary(forKey: Self.lastOptionsKey) as? [String: Bool] else {
            return Options(caseSensitive: caseSensitive)
        }
        let regex = saved["regex"] ?? false
        return Options(
            regularExpression: regex,
            caseSensitive: saved["case"] ?? caseSensitive,
            wholeWords: !regex && saved["words"] == true
        )
    }

    func remember(_ options: Options, in defaults: UserDefaults = .standard) {
        guard rememberOptions else { return }
        defaults.set([
            "regex": options.regularExpression,
            "case": options.caseSensitive,
            "words": options.wholeWords && !options.regularExpression
        ], forKey: Self.lastOptionsKey)
    }

    @MainActor
    func applyChanges(from previous: SearchPreferences, in defaults: UserDefaults = .standard) {
        if previous.rememberHistory && !rememberHistory {
            SearchHistory.clear(in: defaults)
        }
        if previous.rememberOptions && !rememberOptions {
            defaults.removeObject(forKey: Self.lastOptionsKey)
        } else if rememberOptions && previous.caseSensitive != caseSensitive {
            var options = initialOptions(in: defaults)
            options.caseSensitive = caseSensitive
            remember(options, in: defaults)
        }
    }
}

/// Recents are opt-in and independent of the current document's recovery state.
/// Store only committed searches, never replacements or intermediate keystrokes.
@MainActor
enum SearchHistory {
    static let didChange = Notification.Name("LighTxt.SearchHistoryDidChange")
    private static let key = "LighTxt.Search.RecentQueries"
    private static let legacyKey = "LighTxt.find.recent"
    private static let limit = 8

    private static func eligible(_ query: String) -> Bool {
        !query.isEmpty && query.utf8.count <= 1_024
    }

    static func entries(in defaults: UserDefaults = .standard) -> [String] {
        let saved = defaults.stringArray(forKey: key) ?? defaults.stringArray(forKey: legacyKey) ?? []
        return saved.prefix(limit).filter(eligible)
    }

    static func record(_ query: String, preferences: SearchPreferences, in defaults: UserDefaults = .standard) {
        guard preferences.rememberHistory, eligible(query) else { return }
        var recent = entries(in: defaults)
        guard recent.first != query else { return }
        recent.removeAll { $0 == query }
        recent.insert(query, at: 0)
        defaults.set(Array(recent.prefix(limit)), forKey: key)
        defaults.removeObject(forKey: legacyKey)
        NotificationCenter.default.post(name: didChange, object: nil)
    }

    static func clear(in defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: key)
        // Remove recents saved by NSSearchField in earlier builds, too.
        defaults.removeObject(forKey: legacyKey)
        NotificationCenter.default.post(name: didChange, object: nil)
    }
}
