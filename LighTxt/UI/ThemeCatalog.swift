import AppKit
import os

extension Notification.Name {
    /// Posted on the main thread after publishing the new light/dark pair.
    static let lighTxtThemeDidChange = Notification.Name("LighTxt.ThemeDidChange")
}

enum ThemeToken: String, CaseIterable {
    case key, string, number, keyword, literal, comment, punctuation, tag, entity, heading, link, code, list, error
}

/// A complete, immutable set of display colors. The gallery and the document
/// surfaces both use these values. Previewing a theme never touches a document.
struct ThemePreset: Identifiable {
    let id: String
    let name: String
    let isDark: Bool
    let editorBackground: NSColor
    let windowBackground: NSColor
    let structureCanvas: NSColor
    let structureKey: NSColor
    let chromeBackground: NSColor
    let gutterBackground: NSColor
    let separator: NSColor
    let primaryText: NSColor
    let secondaryText: NSColor
    let accent: NSColor
    let selection: NSColor
    let match: NSColor
    let currentLine: NSColor
    let error: NSColor
    private var syntax: [ThemeToken: NSColor]

    subscript(token: ThemeToken) -> NSColor { syntax[token] ?? primaryText }

    init(
        _ id: String, _ name: String, dark: Bool, canvas: UInt32, ink: UInt32, muted: UInt32,
        accent: UInt32, key: UInt32, string: UInt32, number: UInt32, keyword: UInt32, literal: UInt32
    ) {
        self.id = id
        self.name = name
        isDark = dark
        let original = id == "lighTxtLight" || id == "lighTxtDark"
        let paper = Self.color(canvas)
        let tint = Self.color(accent)
        // Use an opaque tint for alternate surfaces, so they stay legible
        // independently of the material behind the window.
        func surface(_ strength: CGFloat) -> NSColor {
            paper.blended(withFraction: strength, of: tint) ?? paper
        }
        editorBackground = paper
        primaryText = Self.color(ink)
        secondaryText = Self.color(muted)
        self.accent = tint
        structureKey = Self.color(dark ? 0xBBBBBB : 0x565656)
        structureCanvas = original ? Self.color(dark ? 0x131313 : 0xFFFFFF) : paper
        windowBackground = surface(dark ? 0.04 : 0.025)
        chromeBackground = surface(dark ? 0.075 : 0.05)
        gutterBackground = surface(dark ? 0.035 : 0.03)
        separator = surface(dark ? 0.29 : 0.21)
        selection = surface(dark ? 0.61 : 0.52).withAlphaComponent(dark ? 0.62 : 0.44)
        match = Self.color(dark ? 0xD6A349 : 0xE8AA00).withAlphaComponent(dark ? 0.32 : 0.25)
        currentLine = surface(dark ? 0.11 : 0.065)
        error = Self.color(dark ? 0xFF838B : 0xAB1837)
        syntax = [
            .key: Self.color(key), .string: Self.color(string), .number: Self.color(number),
            .keyword: Self.color(keyword), .literal: Self.color(literal), .comment: secondaryText,
            .punctuation: original ? Self.color(dark ? 0xA3B3B3 : 0x4F6366) : primaryText,
            .tag: Self.color(key), .entity: Self.color(dark ? 0xE8B05E : 0x805417),
            .heading: tint, .link: Self.color(number), .code: Self.color(literal),
            .list: tint, .error: error
        ]
    }

    func applying(_ overrides: [String: UInt32]?) -> Self {
        guard let overrides else { return self }
        var result = self
        for (key, value) in overrides {
            if let token = ThemeToken(rawValue: key), value <= 0xFFFFFF {
                result.syntax[token] = Self.color(value)
            }
        }
        return result
    }

    private static func color(_ rgb: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                blue: CGFloat(rgb & 255) / 255, alpha: 1)
    }

    static let light = [
        Self("lighTxtLight", "LighTxt", dark: false, canvas: 0xFDFEFE, ink: 0x292929, muted: 0x526B6E,
             accent: 0x0B7378, key: 0x126984, string: 0x0A6654, number: 0x3B63B0, keyword: 0x29619C, literal: 0x6B4CAD),
        Self("frost", "Frost", dark: false, canvas: 0xF5F9FF, ink: 0x172B48, muted: 0x506682,
             accent: 0x175EC2, key: 0x194CAD, string: 0x007269, number: 0xA03C0D, keyword: 0x6334AA, literal: 0xAB2556),
        Self("fern", "Fern", dark: false, canvas: 0xF4F9F1, ink: 0x1F3527, muted: 0x546B59,
             accent: 0x24663C, key: 0x285C43, string: 0x755A11, number: 0x6950A0, keyword: 0x954108, literal: 0x126477),
        Self("linen", "Linen", dark: false, canvas: 0xFEF6E4, ink: 0x3B2F20, muted: 0x74634C,
             accent: 0x985210, key: 0x96500B, string: 0x526A19, number: 0x9E334A, keyword: 0x1A687C, literal: 0x784999),
        Self("quartz", "Quartz", dark: false, canvas: 0xFFF6F7, ink: 0x422636, muted: 0x795969,
             accent: 0xAA2558, key: 0x9D2957, string: 0x6B4897, number: 0x056877, keyword: 0xA14032, literal: 0x354D99),
        Self("lilac", "Lilac", dark: false, canvas: 0xF8F6FF, ink: 0x30264A, muted: 0x675D80,
             accent: 0x6440AF, key: 0x6847AD, string: 0x076B73, number: 0xA33D24, keyword: 0x9C326D, literal: 0x225CA7),
        Self("stone", "Stone", dark: false, canvas: 0xF7F7F6, ink: 0x191A1C, muted: 0x646568,
             accent: 0x42464B, key: 0x35373B, string: 0x546066, number: 0x70483B, keyword: 0x222427, literal: 0x4A475F),
        Self("lagoon", "Lagoon", dark: false, canvas: 0xECFBFA, ink: 0x133D41, muted: 0x466A72,
             accent: 0x036A6B, key: 0x026968, string: 0x3C638E, number: 0xB12D46, keyword: 0x6D4798, literal: 0x8F5308)
    ]

    static let dark = [
        Self("lighTxtDark", "LighTxt", dark: true, canvas: 0x0E1012, ink: 0xE0E0E0, muted: 0x94ADB0,
             accent: 0x47BFB8, key: 0x5CB8CC, string: 0x63CFA6, number: 0x82ADF5, keyword: 0x6BB0E8, literal: 0xB891EB),
        Self("midnight", "Midnight", dark: true, canvas: 0x0E1931, ink: 0xE2EDFF, muted: 0x94ACD4,
             accent: 0x7BB1FF, key: 0x89BEFF, string: 0x65DFCB, number: 0xFFC479, keyword: 0xC59AFF, literal: 0xFF9FC6),
        Self("canopy", "Canopy", dark: true, canvas: 0x11231E, ink: 0xE4F4DD, muted: 0x91B6A1,
             accent: 0x9DD493, key: 0xACE4A1, string: 0xF6CF86, number: 0xD5ADFF, keyword: 0xFC9F82, literal: 0x70DBE5),
        Self("ember", "Ember", dark: true, canvas: 0x261B18, ink: 0xF7E8D5, muted: 0xC1A494,
             accent: 0xFFAA70, key: 0xFFB16A, string: 0xCEE286, number: 0xFF92A0, keyword: 0x7BD5E0, literal: 0xDDB3FF),
        Self("merlot", "Merlot", dark: true, canvas: 0x2A1622, ink: 0xFFE4EF, muted: 0xC49EAE,
             accent: 0xFF95BC, key: 0xFFA4C3, string: 0xD3AAFA, number: 0x76DFDA, keyword: 0xFFAA8B, literal: 0xA4BCFF),
        Self("nebula", "Nebula", dark: true, canvas: 0x1E1932, ink: 0xF6F0FF, muted: 0xB2A5CF,
             accent: 0xCDA2FF, key: 0xC9A7FF, string: 0x7AE0D5, number: 0xFFAA7A, keyword: 0xFEA1DC, literal: 0x83BFFF),
        Self("carbon", "Carbon", dark: true, canvas: 0x111214, ink: 0xF3F4F6, muted: 0xA5AAAF,
             accent: 0xD3D7DE, key: 0xF7F9FF, string: 0xABBFCB, number: 0xDFBBA3, keyword: 0xDFE3EB, literal: 0xC8C1DA),
        Self("abyss", "Abyss", dark: true, canvas: 0x06232E, ink: 0xDFF7FA, muted: 0x90B5BE,
             accent: 0x53DDD6, key: 0x4BE5DB, string: 0xA4C9FF, number: 0xFF9FA7, keyword: 0xD6AAFF, literal: 0xFCD289)
    ]
}

/// Only stable IDs and sRGB overrides are persisted. A missing preset falls
/// back to the built-in LighTxt palette for that appearance.
struct ThemeSelection: Codable, Equatable {
    var lightID = ThemePreset.light[0].id
    var darkID = ThemePreset.dark[0].id
    var overrides: [String: [String: UInt32]] = [:]

    func preset(dark: Bool) -> ThemePreset {
        let presets = dark ? ThemePreset.dark : ThemePreset.light
        let id = dark ? darkID : lightID
        return presets.first { $0.id == id } ?? presets[0]
    }

    func palette(dark: Bool) -> ThemePreset {
        let selected = preset(dark: dark)
        return selected.applying(overrides[selected.id])
    }
}

/// AppKit may resolve a dynamic color off the main thread. Swap both palettes
/// together and consult only memory inside providers, never UserDefaults.
enum ThemeCatalog {
    private static let palettes = OSAllocatedUnfairLock(
        initialState: (light: ThemePreset.light[0], dark: ThemePreset.dark[0])
    )

    static func install(_ selection: ThemeSelection) {
        let pair = (light: selection.palette(dark: false), dark: selection.palette(dark: true))
        palettes.withLock { $0 = pair }
    }

    static func adaptive(_ color: @escaping (ThemePreset) -> NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let palette = palettes.withLock { dark ? $0.dark : $0.light }
            return color(palette)
        }
    }
}
