import AppKit

enum SyntaxPalette {
    // One adaptive color per role instead of allocating a dynamic color for
    // every span each time a viewport is painted.
    private static let colors = Dictionary(uniqueKeysWithValues: ThemeToken.allCases.map { token in
        (token, ThemeCatalog.adaptive { $0[token] })
    })

    static func color(for kind: SyntaxSemanticKind) -> NSColor {
        colors[token(for: kind)] ?? LighTxtTheme.primaryText
    }

    static func token(for kind: SyntaxSemanticKind) -> ThemeToken {
        switch kind {
        case .string, .attributeValue: .string
        case .number: .number
        case .keyword, .directive: .keyword
        case .boolean, .null: .literal
        case .comment, .quoteMarker: .comment
        case .key, .attributeName: .key
        case .punctuation, .operator: .punctuation
        case .tag: .tag
        case .entity, .anchor, .alias: .entity
        case .heading: .heading
        case .emphasis, .link: .link
        case .code, .codeFence: .code
        case .listMarker: .list
        case .error: .error
        }
    }

    static func attributes(
        for kind: SyntaxSemanticKind,
        appearance: NSAppearance
    ) -> [NSAttributedString.Key: Any] {
        var result: [NSAttributedString.Key: Any] = [
            .foregroundColor: LighTxtTheme.resolved(color(for: kind), for: appearance)
        ]
        switch kind {
        case .comment:
            result[.obliqueness] = 0.08
        case .error:
            result[.underlineStyle] = NSUnderlineStyle.patternDot.rawValue | NSUnderlineStyle.single.rawValue
            result[.underlineColor] = result[.foregroundColor]
        default:
            break
        }
        return result
    }
}
