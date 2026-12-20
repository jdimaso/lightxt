import AppKit

nonisolated struct TablePreferences: Codable, Equatable, Sendable {
    enum Density: String, Codable, CaseIterable, Sendable {
        case compact, standard, roomy

        func rowHeight(standard: CGFloat = 28) -> CGFloat {
            switch self {
            case .compact: max(20, standard - 6)
            case .standard: standard
            case .roomy: standard + 8
            }
        }
    }

    enum HeaderMode: String, Codable, CaseIterable, Sendable {
        case automatic, always, never
    }

    enum Statistic: String, Codable, CaseIterable, Sendable {
        case selected, filled, numeric, sum, average, median, minimum, maximum
    }

    var density: Density = .standard
    var alternatingRows = true
    var headerMode: HeaderMode = .automatic
    var freezeFirstColumn = false
    var columnWidth = 0
    var autoSizeColumns = false
    var distinguishEmptyValues = false
    var copyWithHeaders = false
    var statistics = Set(Statistic.allCases)

    /// Measure only a bounded prefix of each preview already in memory.
    /// A long field should never turn opening a table into a full value scan.
    @MainActor
    func initialWidth(
        defaultWidth: @autoclosure () -> CGFloat,
        title: String, font: NSFont, minimum: CGFloat = 90,
        sample: () -> [String]
    ) -> CGFloat {
        guard autoSizeColumns else {
            return columnWidth > 0 ? CGFloat(min(800, max(72, columnWidth))) : defaultWidth()
        }
        func width(_ value: String, _ font: NSFont) -> CGFloat {
            let prefix = String(decoding: value.utf8.prefix(256), as: UTF8.self)
            return ceil((prefix as NSString).size(withAttributes: [.font: font]).width)
        }
        var result = max(minimum, width(title, .systemFont(ofSize: 12, weight: .medium)) + 42)
        for value in sample().prefix(24) {
            if result >= 440 { break }
            result = max(result, width(value, font) + 22)
        }
        return min(result, 440)
    }
}
