import AppKit
import CoreText

/// A read-only, single-line value. Leave selection, disclosure and context
/// menus to the owning table everywhere except the actual link glyphs.
@MainActor
final class JSONLinkLabel: NSTextField {
    private var links: [JSONWebLink] = []
    var openURL: (URL) -> Bool = { NSWorkspace.shared.open($0) }

    func setWebLinks(_ candidates: [JSONWebLink]) {
        guard !links.isEmpty || !candidates.isEmpty else { return }
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let text = NSMutableAttributedString(string: stringValue, attributes: [
            .font: font ?? NSFont.systemFont(ofSize: NSFont.systemFontSize),
            .foregroundColor: textColor ?? NSColor.labelColor,
            .paragraphStyle: style
        ])
        links = candidates.filter { $0.range.length > 0 && NSMaxRange($0.range) <= text.length }
        for link in links {
            text.addAttributes([
                .link: link.url,
                .foregroundColor: NSColor.linkColor,
                .underlineStyle: NSUnderlineStyle.single.rawValue
            ], range: link.range)
        }
        attributedStringValue = text
        setAccessibilityCustomActions(links.map { link in
            NSAccessibilityCustomAction(name: "Open \(link.url.absoluteString)") { [weak self] in
                self?.openURL(link.url) ?? false
            }
        })
        window?.invalidateCursorRects(for: self)
    }

    /// Use the same positions for the pointing hand and hit testing. Values
    /// may contain Unicode before the URL or multiple URLs in a single line.
    private var linkRects: [(rect: NSRect, url: URL)] {
        guard !links.isEmpty else { return [] }
        let line = CTLineCreateWithAttributedString(attributedStringValue)
        let frame = cell?.titleRect(forBounds: bounds) ?? bounds
        return links.compactMap { link in
            let start = CTLineGetOffsetForStringIndex(line, link.range.location, nil)
            let end = CTLineGetOffsetForStringIndex(line, NSMaxRange(link.range), nil)
            let rect = NSRect(x: frame.minX + min(start, end), y: frame.minY,
                              width: abs(end - start), height: frame.height).intersection(bounds)
            return rect.isEmpty ? nil : (rect, link.url)
        }
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        for link in linkRects { addCursorRect(link.rect, cursor: .pointingHand) }
    }

    func link(atWindowPoint point: NSPoint) -> URL? {
        guard !links.isEmpty else { return nil }
        let local = convert(point, from: nil)
        guard bounds.contains(local) else { return nil }
        return linkRects.first { $0.rect.contains(local) }?.url
    }

    func openLink(for event: NSEvent) -> Bool {
        guard event.type == .leftMouseDown,
              event.modifierFlags.intersection([.control, .option, .shift]).isEmpty,
              let url = link(atWindowPoint: event.locationInWindow) else { return false }
        if event.clickCount == 1, !openURL(url) { NSSound.beep() }
        return true
    }

    override func mouseDown(with event: NSEvent) {
        if !openLink(for: event) { super.mouseDown(with: event) }
    }
}
