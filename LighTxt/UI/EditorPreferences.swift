import Foundation

/// Source editor defaults. Per-window zoom remains independent of the preferred size.
struct EditorPreferences: Codable, Equatable, Sendable {
    var fontSize = 13
    var lineSpacing = 0
    var wordWrap = false
    var showLineNumbers = true
    var highlightCurrentLine = false
    var showInvisibles = false
    var tabWidth = 4
    var insertSpaces = false
    var autoIndent = false
    var highlightMatchingBrackets = false

    var pointSize: CGFloat { CGFloat(min(30, max(9, fontSize))) }
    var spacing: CGFloat { CGFloat(min(12, max(0, lineSpacing))) }
    var tabColumns: Int { min(8, max(1, tabWidth)) }
}
