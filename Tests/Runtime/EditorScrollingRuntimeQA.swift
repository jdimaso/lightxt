#if LIGHTXT_STANDALONE_EDITOR_SCROLL_QA
import AppKit
import Foundation

enum LighTxtSignpost {
    static func begin(_ name: StaticString, bytes: Int64) {}
    static func end(_ name: StaticString, bytes: Int64) {}
}

@main
@MainActor
struct EditorScrollingRuntimeQA {
    static func main() throws {
        guard CommandLine.arguments.count >= 3 else { throw QAError.usage }
        _ = NSApplication.shared
        try assertDocumentWideEditing()
        try assertViewportCoordinates()
        try assertDocumentBoundaries()
        try assertVisibleSyntax()
        try assertJSONWebLinks()
        try assertEditorPreferences()
        try assertBoundedWrappedNavigation()
        try assertLargeFileThemeChanges()
        let fixture = URL(fileURLWithPath: CommandLine.arguments[1])
        let capture = URL(fileURLWithPath: CommandLine.arguments[2])
        let source = try Data(contentsOf: fixture)
        guard source.count == 57_531 else {
            throw QAError.failed("Expected exact 57,531-byte attachment, got \(source.count)")
        }

        let delegate = try QAEditorDelegate(bytes: source)
        let editor = VirtualTextEditorView(
            frame: NSRect(x: 0, y: 0, width: 1_000, height: 720)
        )
        editor.editorDelegate = delegate
        editor.layoutSubtreeIfNeeded()

        guard let scrollView = descendant(of: editor, as: NSScrollView.self),
              let textView = descendant(of: editor, as: NSTextView.self) else {
            throw QAError.failed("Could not inspect the production Edit hierarchy")
        }
        guard !scrollView.hasVerticalScroller else {
            throw QAError.failed("Edit exposed a second viewport-only vertical scroller")
        }
        let wholeDocumentScrollers = editor.subviews.compactMap { $0 as? NSScroller }
        guard wholeDocumentScrollers.count == 1 else {
            throw QAError.failed(
                "Expected one whole-document Edit scroller, found \(wholeDocumentScrollers.count)"
            )
        }
        guard let wholeDocumentScroller = wholeDocumentScrollers.first as? LighTxtComfortScroller,
              scrollView.horizontalScroller is LighTxtComfortScroller else {
            throw QAError.failed("Edit did not install the production comfort scrollers")
        }
        try assertComfortScrollerMetrics()
        let expectedWholeDocumentWidth = LighTxtComfortScroller.scrollerWidth(
            for: .small,
            scrollerStyle: .overlay
        )
        guard abs(wholeDocumentScroller.bounds.width - expectedWholeDocumentWidth) < 0.5 else {
            throw QAError.failed(
                "Whole-document scroller width was \(wholeDocumentScroller.bounds.width), "
                    + "expected \(expectedWholeDocumentWidth)"
            )
        }
        guard let horizontalScroller = scrollView.horizontalScroller else {
            throw QAError.failed("Edit horizontal comfort scroller disappeared during layout")
        }
        let nativeHorizontalHeight = NSScroller.scrollerWidth(
            for: horizontalScroller.controlSize,
            scrollerStyle: horizontalScroller.scrollerStyle
        )
        let expectedHorizontalHeight = LighTxtComfortScroller.scrollerWidth(
            for: horizontalScroller.controlSize,
            scrollerStyle: horizontalScroller.scrollerStyle
        )
        guard abs(horizontalScroller.bounds.height - expectedHorizontalHeight) < 0.5,
              horizontalScroller.bounds.height >= nativeHorizontalHeight + 1.5 else {
            throw QAError.failed(
                "Edit managed horizontal scroller was not physically widened: "
                    + "actual \(horizontalScroller.bounds.height), native \(nativeHorizontalHeight), "
                    + "expected \(expectedHorizontalHeight)"
            )
        }
        guard scrollView.autohidesScrollers else {
            throw QAError.failed("Edit comfort scroller forced the horizontal bar to remain visible")
        }

        let clip = scrollView.contentView
        // AppKit has used both x=0 and a negative ruler-adjusted clip origin
        // across supported macOS releases. Treat the laid-out origin as the
        // visual leading edge and assert every subsequent delta from it.
        let leadingX = clip.bounds.minX
        let rulerWidth = scrollView.verticalRulerView?.ruleThickness ?? 0
        guard rulerWidth > 0,
              abs(leadingX) < 0.5 || abs(leadingX + rulerWidth) < 0.5 else {
            throw QAError.failed(
                "Edit initialized outside the supported ruler coordinate models: \(leadingX)"
            )
        }
        let maximumY = max(0, textView.frame.height - clip.bounds.height)
        guard maximumY > 100 else {
            throw QAError.failed(
                "Edit text geometry was not scrollable: text \(textView.frame.height), clip \(clip.bounds.height)"
            )
        }
        clip.scroll(to: NSPoint(x: leadingX, y: maximumY))
        scrollView.reflectScrolledClipView(clip)
        NotificationCenter.default.post(
            name: NSView.boundsDidChangeNotification,
            object: clip
        )
        pumpRunLoop(for: 0.2)
        guard clip.bounds.minY >= maximumY - 2 else {
            throw QAError.failed("Edit reset before reaching the attached fixture's bottom")
        }
        guard abs(clip.bounds.minX - leadingX) < 0.5 else {
            throw QAError.failed("Vertical Edit scrolling introduced horizontal delta \(clip.bounds.minX - leadingX)")
        }

        editor.reloadPreservingSelection()
        editor.layoutSubtreeIfNeeded()
        let reloadedMaximumY = max(0, textView.frame.height - clip.bounds.height)
        guard clip.bounds.minY > reloadedMaximumY * 0.80 else {
            throw QAError.failed(
                "Edit/View mode-style reload lost its scroll position: \(clip.bounds.minY) / \(reloadedMaximumY)"
            )
        }
        guard abs(clip.bounds.minX - leadingX) < 0.5 else {
            throw QAError.failed("Mode-style Edit reload inherited horizontal delta \(clip.bounds.minX - leadingX)")
        }

        // A real user horizontal scroll is intentional and should survive a
        // bounded reload; vertical paging alone must never manufacture one.
        let deliberateDelta = min(160, max(0, textView.frame.width - clip.bounds.width))
        let deliberateX = leadingX + deliberateDelta
        guard deliberateDelta > 20 else {
            throw QAError.failed("Fixture unexpectedly has no horizontal Edit extent")
        }
        clip.scroll(to: NSPoint(x: deliberateX, y: clip.bounds.minY))
        scrollView.reflectScrolledClipView(clip)
        NotificationCenter.default.post(
            name: NSView.boundsDidChangeNotification,
            object: clip
        )
        editor.reloadPreservingSelection()
        guard abs(clip.bounds.minX - deliberateX) < 2 else {
            throw QAError.failed(
                "Deliberate horizontal Edit position was not retained: \(clip.bounds.minX) / \(deliberateX)"
            )
        }

        clip.scroll(to: NSPoint(x: leadingX, y: clip.bounds.minY))
        scrollView.reflectScrolledClipView(clip)
        NotificationCenter.default.post(
            name: NSView.boundsDidChangeNotification,
            object: clip
        )
        editor.reloadPreservingSelection()
        guard abs(clip.bounds.minX - leadingX) < 0.5 else {
            throw QAError.failed("Returning Edit to the leading edge did not persist")
        }

        try captureView(editor, to: capture)

        editor.appearance = NSAppearance(named: .darkAqua)
        editor.layoutSubtreeIfNeeded()
        pumpRunLoop(for: 0.25)
        guard clip.bounds.minY > reloadedMaximumY * 0.80,
              abs(clip.bounds.minX - leadingX) < 0.5 else {
            throw QAError.failed("Dark appearance changed Edit's retained viewport")
        }
        let darkCapture = capture
            .deletingPathExtension()
            .appendingPathExtension("dark.png")
        try captureView(editor, to: darkCapture)
        print(
            "Edit scrolling QA passed: exact=57,531 bytes, one vertical scroller, "
                + "top→bottom=\(String(format: "%.1f", maximumY)) pt, reload retained position, "
                + "vertical leading x=\(String(format: "%.1f", leadingX)) / deliberate "
                + "horizontal x retained; native auto-hiding scrollers are +2 pt; "
                + "light/dark captures rendered"
        )
    }

    private static func assertEditorPreferences() throws {
        let settings = LighTxtSettings.shared
        let previous = settings.editor
        defer { settings.editor = previous }
        let firstLine = "  {\"name\": \"🐝 }\", \"values\": [1, 2]}"
        let sample = firstLine + "\r\n\t" + String(repeating: "another word ", count: 60)
        let bytes = Data(sample.utf8)
        let delegate = try QAEditorDelegate(bytes: bytes)
        delegate.editorSyntaxFileType = .json
        let editor = VirtualTextEditorView(frame: NSRect(x: 0, y: 0, width: 500, height: 300))
        editor.editorDelegate = delegate
        editor.layoutSubtreeIfNeeded()
        guard let scroll = descendant(of: editor, as: NSScrollView.self),
              let text = descendant(of: editor, as: NSTextView.self),
              let layout = text.layoutManager, let storage = text.textStorage else {
            throw QAError.failed("Missing settings target")
        }
        let match = (sample as NSString).range(of: "values")
        let byte = Int64(firstLine.utf8.count - "values\": [1, 2]}".utf8.count)
        let caret = Int64(firstLine.utf8.count)
        editor.scrollTo(byteRange: caret..<caret)
        editor.setSearchHighlights([byte..<(byte + 6)])
        var preferences = EditorPreferences()
        preferences.fontSize = 17
        preferences.lineSpacing = 4
        preferences.wordWrap = true
        preferences.showLineNumbers = false
        preferences.highlightCurrentLine = true
        preferences.showInvisibles = true
        preferences.tabWidth = 3
        preferences.insertSpaces = true
        preferences.autoIndent = true
        preferences.highlightMatchingBrackets = true
        settings.editor = preferences
        NotificationCenter.default.post(name: .lighTxtThemeDidChange, object: nil)
        editor.layoutSubtreeIfNeeded()
        let deadline = Date().addingTimeInterval(3)
        while layout.temporaryAttribute(.underlineStyle, atCharacterIndex: 2, effectiveRange: nil) == nil {
            guard Date() < deadline else { throw QAError.failed("Missing highlight for opening brace") }
            pumpRunLoop(for: 0.01)
        }
        let closing = (firstLine as NSString).length - 1
        guard layout.temporaryAttribute(.underlineStyle, atCharacterIndex: closing, effectiveRange: nil) != nil,
              layout.temporaryAttribute(.backgroundColor, atCharacterIndex: match.location, effectiveRange: nil) != nil,
              layout.temporaryAttribute(.backgroundColor, atCharacterIndex: match.location - 1, effectiveRange: nil) == nil,
              let style = storage.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle,
              let font = storage.attribute(.font, at: 0, effectiveRange: nil) as? NSFont,
              font.pointSize == 17, style.lineSpacing == 4,
              abs(style.defaultTabInterval - 3 * (" " as NSString).size(withAttributes: [.font: font]).width) < 0.1,
              !scroll.rulersVisible, !scroll.hasHorizontalScroller, text.textContainer?.widthTracksTextView == true,
              text.frame.width <= scroll.contentSize.width + 1, editor.selectedGlobalByteRange == caret..<caret,
              text.string == sample, !delegate.engine.hasUnsavedChanges else {
            throw QAError.failed("Live layout, bracket matching, search decoration, or byte selection changed")
        }
        let output = URL(fileURLWithPath: CommandLine.arguments[2]).deletingLastPathComponent()
        try captureView(editor, to: output.appendingPathComponent("editor-preferences.png"))

        editor.setSearchHighlights([])
        guard layout.temporaryAttribute(.backgroundColor, atCharacterIndex: match.location, effectiveRange: nil) == nil else {
            throw QAError.failed("Clearing search left a temporary background")
        }
        text.insertNewline(nil)
        text.insertTab(nil)
        let expected = firstLine + "\r\n   " + sample.dropFirst(firstLine.count)
        let snapshot = try delegate.editorSnapshot()
        guard text.string == expected, try snapshot.data(in: 0..<snapshot.byteCount) == Data(expected.utf8),
              delegate.engine.undo(), delegate.engine.undo(),
              try delegate.editorSnapshot().data(in: 0..<Int64(bytes.count)) == bytes else {
            throw QAError.failed("Automatic indentation or tab stops did not round-trip CRLF through undo")
        }
        editor.reloadPreservingSelection()
        editor.setTextEditable(false)
        guard !text.isEditable, text.isSelectable else { throw QAError.failed("Read-only source disabled selection") }
        editor.setTextEditable(true)
        settings.editor = EditorPreferences()
        editor.layoutSubtreeIfNeeded()
        guard scroll.rulersVisible, scroll.hasHorizontalScroller, text.frame.width > scroll.contentSize.width,
              text.string == sample, !delegate.engine.hasUnsavedChanges else {
            throw QAError.failed("Disabling word wrap did not restore geometry")
        }

        let giant = try QAEditorDelegate(bytes: Data(repeating: 0x61, count: 1 << 20))
        editor.editorDelegate = giant
        editor.scrollTo(byteRange: 500_000..<500_000)
        settings.editor = preferences
        settings.editor = EditorPreferences()
        guard text.string.utf8.count <= 8_192, text.textContainer?.widthTracksTextView == true,
              editor.selectedGlobalByteRange == 500_000..<500_000, !giant.engine.hasUnsavedChanges,
              editor.purgeRebuildableResidentMemory() else {
            throw QAError.failed("Appearance settings bypassed long-line safety limits")
        }
        settings.editor = preferences
        guard editor.hasPurgedRebuildableResidentMemory, text.string.isEmpty else {
            throw QAError.failed("Changing editor settings rematerialized a purged document")
        }
        print("Editor preferences QA passed: wrapping, ruler, layout, Unicode search, bracket pairing, CRLF indentation, undo, read-only, long lines, purge.")
    }

    private static func assertBoundedWrappedNavigation() throws {
        let settings = LighTxtSettings.shared
        let previous = settings.editor
        defer { settings.editor = previous }
        settings.editor = EditorPreferences()
        let frame = NSRect(x: 0, y: 0, width: 550, height: 350)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let editor = VirtualTextEditorView(frame: frame)
        window.contentView = editor
        let lines = String(repeating: "é+ data one é+ data two é+\n", count: 140_000)
        let source = try QAEditorDelegate(bytes: Data(lines.utf8))
        source.editorSyntaxFileType = .plainText
        editor.editorDelegate = source
        editor.layoutSubtreeIfNeeded()
        let target: Int64 = 3_000_000
        editor.scrollTo(byteRange: target..<target)
        pumpRunLoop(for: 0.2)
        guard editor.selectedGlobalByteRange == target..<target, editor.visibleGlobalByteRange.contains(target) else {
            throw QAError.failed("Finishing syntax moved a multi-megabyte source jump")
        }
        settings.editor.wordWrap = true
        let dense = try QAEditorDelegate(bytes: Data(String(repeating: "é\r\n", count: 300_000).utf8))
        dense.editorSyntaxFileType = .plainText
        editor.editorDelegate = dense
        editor.scrollTo(byteRange: 800_000..<800_002)
        editor.layoutSubtreeIfNeeded()
        pumpRunLoop(for: 0.15)
        let snapshot = try editor.presentationSnapshot()
        guard let scroll = descendant(of: editor, as: NSScrollView.self),
              let text = descendant(of: editor, as: NSTextView.self),
              let container = text.textContainer,
              container.containerSize.width + 2 * text.textContainerInset.width
                <= scroll.contentSize.width - scroll.contentView.contentInsets.left + 0.5,
              snapshot.data.count <= 32_768 * 4, snapshot.data.count.isMultiple(of: 4),
              snapshot.data.starts(with: "é\r\n".utf8),
              editor.selectedGlobalByteRange == 800_000..<800_002, editor.visibleGlobalByteRange.contains(800_000) else {
            throw QAError.failed("Dense wrapped viewport clipped the ruler, split a record, or lost selection")
        }
        text.moveToEndOfDocument(nil)
        let end = dense.editorDocumentByteCount
        guard editor.selectedGlobalByteRange == end..<end, editor.visibleGlobalByteRange.upperBound == end else {
            throw QAError.failed("Dense wrapped source lost true EOF")
        }
    }

    /// Use a sparse prefix to exercise real 64-bit file offsets. Theme switches
    /// must not call loadViewport again or destroy a distant selection.
    private static func assertLargeFileThemeChanges() throws {
        let base: Int64 = 24 << 30
        let bytes = Data(String(repeating: "record with a finite line length and a Unicode value é\n", count: 25_000).utf8)
        let delegate = try QAEditorDelegate(bytes: bytes, sparsePrefix: base)
        delegate.editorSyntaxFileType = .plainText
        let editor = VirtualTextEditorView(frame: NSRect(x: 0, y: 0, width: 980, height: 560))
        let start = base + Int64(bytes.count / 2)
        editor.initialSourcePosition = (start, nil)
        editor.editorDelegate = delegate
        editor.layoutSubtreeIfNeeded()
        editor.scrollTo(byteRange: start..<(start + 6))
        pumpRunLoop(for: 0.15)
        let previous = editor.viewportRange
        let reads = delegate.loadedWindows
        let settings = LighTxtSettings.shared
        let original = settings.editor
        defer {
            ThemeCatalog.install(ThemeSelection())
            settings.editor = original
        }
        guard previous.lowerBound > base, previous.count <= VirtualTextEditorView.maximumViewportBytes,
              reads == 1 else { throw QAError.failed("Restoring a distant position loaded unnecessary data") }
        for preset in ThemePreset.light + ThemePreset.dark {
            var selection = ThemeSelection()
            if preset.isDark { selection.darkID = preset.id }
            else { selection.lightID = preset.id }
            ThemeCatalog.install(selection)
            editor.appearance = NSAppearance(named: preset.isDark ? .darkAqua : .aqua)
            NotificationCenter.default.post(name: .lighTxtThemeDidChange, object: nil)
        }
        settings.editor.wordWrap.toggle()
        settings.editor.showInvisibles.toggle()
        pumpRunLoop(for: 0.2)
        guard editor.viewportRange == previous, delegate.loadedWindows == reads,
              editor.selectedGlobalByteRange == start..<(start + 6),
              editor.visibleGlobalByteRange.contains(start),
              !delegate.engine.hasUnsavedChanges else {
            throw QAError.failed("Changing the theme reloaded the 24 GiB file or moved its selection")
        }
        print("All 16 themes on sparse 24 GiB source retained the selection and bounded window.")
    }

    private static func assertDocumentWideEditing() throws {
        let multiline = Data(String(repeating: "1234567\n", count: 160_000).utf8)
        let singleLine = Data(repeating: 0x78, count: 65_536)
        for bytes in [multiline, singleLine] {
            let delegate = try QAEditorDelegate(bytes: bytes)
            let editor = VirtualTextEditorView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
            editor.editorDelegate = delegate
            guard let text = descendant(of: editor, as: NSTextView.self) else { throw QAError.failed("Missing editor") }
            text.selectAll(nil)
            guard editor.selectedGlobalByteRange == 0..<Int64(bytes.count) else {
                throw QAError.failed("Select All stopped at a viewport boundary")
            }
            for action in [#selector(NSText.copy(_:)), #selector(NSText.cut(_:)), #selector(NSText.delete(_:))] {
                guard text.validateMenuItem(NSMenuItem(title: "", action: action, keyEquivalent: "")) else {
                    throw QAError.failed("Edit menu disabled \(NSStringFromSelector(action)) for Select All")
                }
            }
            var copyItem: NSPasteboardItem?
            guard editor.transferExtendedSelection(cut: false, publish: { copyItem = $0 }) else {
                throw QAError.failed("Document-wide copy fell back to the viewport")
            }
            text.insertText("x", replacementRange: text.selectedRange())
            pumpRunLoop(for: 0.02)
            guard delegate.editorDocumentByteCount == 1, text.string == "x",
                  delegate.engine.undo(), try delegate.editorSnapshot().data(in: 0..<Int64(bytes.count)) == bytes,
                  delegate.engine.redo(), try delegate.editorSnapshot().data(in: 0..<1) == Data("x".utf8) else {
                throw QAError.failed("Document-wide replacement did not round-trip through one undo and redo")
            }
            try delegate.engine.save()
            delegate.engine.close()
            guard copyItem?.data(forType: .string) == bytes else {
                throw QAError.failed("Deferred clipboard bytes changed after replacing, saving and closing")
            }
        }

        let delegate = try QAEditorDelegate(bytes: multiline)
        let editor = VirtualTextEditorView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        editor.editorDelegate = delegate
        guard let text = descendant(of: editor, as: NSTextView.self) else { throw QAError.failed("Missing editor") }
        text.selectAll(nil)
        text.moveRight(nil)
        guard editor.selectedGlobalByteRange == Int64(multiline.count)..<Int64(multiline.count) else {
            throw QAError.failed("Right arrow stopped at the viewport boundary after Select All")
        }
        let caret = Int64(multiline.count - 10)..<Int64(multiline.count - 10)
        for anchor in [caret.lowerBound - 24, caret.lowerBound - 400_000, 0] {
            editor.restoreRecoverySelection(caret, viewportByteOffset: anchor)
            pumpRunLoop(for: 0.08)
            guard editor.selectedGlobalByteRange == caret, delegate.lastSelection == caret else {
                throw QAError.failed("Recovery moved the caret to \(editor.selectedGlobalByteRange) at viewport \(anchor)")
            }
        }
        let offscreen = Int64(10)..<Int64(20)
        editor.restorePresentationState(.init(selection: offscreen, anchorByteOffset: Int64(multiline.count - 100),
                                              horizontalOffset: 0))
        guard text.selectedRange().length == 0, editor.selectedGlobalByteRange == offscreen,
              text.validateMenuItem(NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "")),
              text.validateMenuItem(NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "")),
              text.validateMenuItem(NSMenuItem(title: "Delete", action: #selector(NSText.delete(_:)), keyEquivalent: "")) else {
            throw QAError.failed("Restoring an offscreen document selection disabled its edit commands")
        }
        delegate.editorAllowsTextMutation = false
        var publishedWhileSuspended = false
        guard !text.validateMenuItem(NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "")),
              editor.transferExtendedSelection(cut: true, publish: { _ in publishedWhileSuspended = true }),
              !publishedWhileSuspended, delegate.editorDocumentByteCount == Int64(multiline.count) else {
            throw QAError.failed("Cut changed a suspended document or its pasteboard")
        }
        delegate.editorAllowsTextMutation = true
        text.deleteBackward(nil)
        guard delegate.editorDocumentByteCount == Int64(multiline.count - offscreen.count),
              delegate.lastSelection == offscreen.lowerBound..<offscreen.lowerBound, delegate.engine.undo() else {
            throw QAError.failed("Offscreen deletion did not edit the selected document range")
        }
        editor.reloadPreservingSelection()
        let before = text.string.utf8.count
        text.insertText("x", replacementRange: NSRange(location: 0, length: 0))
        guard text.string.utf8.count == before + 1 else { throw QAError.failed("One keystroke reloaded a full viewport") }

        text.selectAll(nil)
        var cutItem: NSPasteboardItem?
        guard editor.transferExtendedSelection(cut: true, publish: { cutItem = $0 }),
              delegate.editorDocumentByteCount == 0,
              cutItem?.data(forType: .string)?.count == multiline.count + 1 else {
            throw QAError.failed("Cut did not retain the entire pre-edit snapshot")
        }
        text.insertText(String(repeating: "x", count: 16_384), replacementRange: text.selectedRange())
        pumpRunLoop(for: 0.03)
        guard text.string.utf8.count <= 8_192, text.textContainer?.widthTracksTextView == true else {
            throw QAError.failed("Pasting a long line bypassed wrapped viewport limits")
        }
        text.selectAll(nil)
        text.deleteBackward(nil)
        pumpRunLoop(for: 0.02)
        guard delegate.editorDocumentByteCount == 0 else { throw QAError.failed("Delete stopped at a viewport boundary") }
    }

    private static func assertDocumentBoundaries() throws {
        enum Action: CaseIterable { case follow, collapse, end, extendEnd, beginning, extendBeginning }
        let replacement = Data("X".utf8)
        let fixtures = [
            Data(String(repeating: "€", count: 4_096).utf8),
            Data((String(repeating: "€\n", count: 152_000) + "Z").utf8),
            Data(String(repeating: "0123456789abcdef0123456789abcde\n", count: 32_768).utf8),
            Data(repeating: 0x61, count: 65_536)
        ]
        for bytes in fixtures {
            let end = Int64(bytes.count)
            for action in Action.allCases {
                try autoreleasepool {
                    let delegate = try QAEditorDelegate(bytes: bytes)
                    let editor = VirtualTextEditorView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
                    editor.editorDelegate = delegate
                    editor.layoutSubtreeIfNeeded()
                    guard let text = descendant(of: editor, as: NSTextView.self) else { throw QAError.failed("Missing editor") }
                    let expected: Range<Int64>
                    switch action {
                    case .follow:
                        editor.scrollTo(byteRange: end..<end)
                        expected = end..<end
                    case .collapse:
                        text.selectAll(nil)
                        text.moveRight(nil)
                        expected = end..<end
                    case .end:
                        text.moveToEndOfDocument(nil)
                        expected = end..<end
                    case .extendEnd:
                        text.moveToEndOfDocumentAndModifySelection(nil)
                        expected = 0..<end
                    case .beginning:
                        editor.scrollTo(byteRange: end..<end)
                        text.moveToBeginningOfDocument(nil)
                        expected = 0..<0
                    case .extendBeginning:
                        editor.scrollTo(byteRange: end..<end)
                        text.moveToBeginningOfDocumentAndModifySelection(nil)
                        expected = 0..<end
                    }
                    guard editor.selectedGlobalByteRange == expected else {
                        throw QAError.failed("\(action) selected \(editor.selectedGlobalByteRange), expected \(expected)")
                    }
                    text.insertText("X", replacementRange: text.selectedRange())
                    pumpRunLoop(for: 0.02)
                    var updated = bytes
                    updated.replaceSubrange(Int(expected.lowerBound)..<Int(expected.upperBound), with: replacement)
                    let snapshot = try delegate.editorSnapshot()
                    guard try snapshot.data(in: 0..<snapshot.byteCount) == updated,
                          delegate.engine.undo(), try delegate.editorSnapshot().data(in: 0..<end) == bytes else {
                        throw QAError.failed("\(action) changed the wrong bytes or failed undo in \(end) bytes")
                    }
                }
            }
        }

        let delegate = try QAEditorDelegate(bytes: fixtures[2])
        let editor = VirtualTextEditorView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        editor.editorDelegate = delegate
        guard let text = descendant(of: editor, as: NSTextView.self) else { throw QAError.failed("Missing editor") }
        let anchor: Int64 = 23
        editor.scrollTo(byteRange: anchor..<anchor)
        text.moveLeftAndModifySelection(nil)
        text.moveToEndOfDocumentAndModifySelection(nil)
        guard editor.selectedGlobalByteRange == anchor..<delegate.editorDocumentByteCount else {
            throw QAError.failed("Extending to EOF lost the native selection anchor: \(editor.selectedGlobalByteRange)")
        }
        text.moveToBeginningOfDocumentAndModifySelection(nil)
        guard editor.selectedGlobalByteRange == 0..<anchor else {
            throw QAError.failed("Reversing a document-wide selection moved its anchor")
        }
    }

    private static func assertViewportCoordinates() throws {
        let ascii = ViewportUTF8Map(data: Data(String(repeating: "x\n", count: 250_000).utf8))
        for offset in stride(from: -1, through: 500_002, by: 7) {
            let clamped = min(500_000, max(0, offset))
            guard ascii.byteOffset(forUTF16Offset: offset, bias: .leading) == clamped,
                  ascii.utf16Offset(forByteOffset: offset, bias: .trailing) == clamped else {
                throw QAError.failed("ASCII byte/UTF-16 offset mismatch at \(offset)")
            }
        }
        guard ascii.lineBreakCount(beforeUTF16Offset: 499_999) == 249_999 else {
            throw QAError.failed("Incorrect line number near the end of a dense viewport")
        }
        // A CRLF across a checkpoint, a supplementary scalar and NSString's
        // other line terminators must all keep their original coordinates.
        let mixed = ViewportUTF8Map(data: Data((String(repeating: "x", count: 2_047)
            + "\r\n🙂\r€\n\u{85}\u{2028}\u{2029}").utf8))
        guard mixed.lineBreakCount(beforeUTF16Offset: 2_048) == 0,
              mixed.lineBreakCount(beforeUTF16Offset: 2_049) == 1,
              mixed.lineBreakCount(beforeUTF16Offset: mixed.utf16Count) == 6,
              mixed.byteOffset(forUTF16Offset: 2_050, bias: .leading) == 2_049,
              mixed.byteOffset(forUTF16Offset: 2_050, bias: .trailing) == 2_053,
              mixed.utf16Offset(forByteOffset: 2_051, bias: .leading) == 2_049,
              mixed.utf16Offset(forByteOffset: 2_051, bias: .trailing) == 2_051 else {
            throw QAError.failed("UTF-16 or gutter mapping lost a mixed-text checkpoint boundary")
        }
    }

    /// Exercise the editor's real glyph hit test without contacting a browser.
    private static func assertJSONWebLinks() throws {
        let longLink = "https://example.org/" + String(repeating: "x", count: 9_000) + "?end=1"
        let fixtures: [(String, String, String?)] = [
            (#"{"url":"https://example.org/path?q=1&b=2#end"}"#, "path", "https://example.org/path?q=1&b=2#end"),
            (#"{"url":"🪴 \"quoted\" \uD83D\uDE80 https:\/\/example.org\/a\u003Fb=1\u0026c=2"}"#,
             "003F", "https://example.org/a?b=1&c=2"),
            (#"{"text":"https://one.example and https://two.example/b"}"#, "two", "https://two.example/b"),
            (#"{"text":"https://one.example and https://two.example/b"}"#, "and", nil),
            (#"{"url":"https://example.org/unterminated"#, "example", nil),
            (#"{"url":"https://example.org/invalid\q"}"#, "example", nil),
            (#"{"url":"file:///tmp/local.txt"}"#, "local", nil),
            (#"{"url":"https://example.org"}"#, "url", nil),
            (#"{"url":"\#(longLink)"}"#, "example", longLink),
            (#"{"url":"https://example.org/"# + String(repeating: "x", count: 70_000) + #""}"#, "example", nil)
        ]
        for (source, needle, expected) in fixtures {
            let delegate = try QAEditorDelegate(bytes: Data(source.utf8))
            delegate.editorSyntaxFileType = .json
            let editor = VirtualTextEditorView(frame: NSRect(x: 0, y: 0, width: 1_000, height: 500))
            editor.editorDelegate = delegate
            editor.layoutSubtreeIfNeeded()
            guard let text = descendant(of: editor, as: NSTextView.self), let layout = text.layoutManager,
                  let container = text.textContainer else { throw QAError.failed("No editor for JSON links") }
            let index = (text.string as NSString).range(of: needle).location
            guard index != NSNotFound else { throw QAError.failed("Expected JSON link sample in the viewport") }
            let glyph = layout.glyphIndexForCharacter(at: index)
            let rect = layout.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container)
            let point = NSPoint(x: rect.midX + text.textContainerOrigin.x, y: rect.midY + text.textContainerOrigin.y)
            for type in [SyntaxFileType.json, .jsonLines, .markdown] {
                delegate.editorSyntaxFileType = type
                let target = editor.jsonWebLink(at: point, modifiers: .command)
                guard target?.absoluteString == (type.hasJSONTree ? expected : nil),
                      editor.jsonWebLink(at: point, modifiers: []) == nil,
                      editor.jsonWebLink(at: point, modifiers: [.command, .shift]) == nil,
                      editor.jsonWebLink(at: .zero, modifiers: .command) == nil,
                      !delegate.engine.hasUnsavedChanges else {
                    throw QAError.failed("Unexpected \(type) command-click on \(needle)")
                }
            }
        }
    }

    private static func assertVisibleSyntax() throws {
        let row = "{\"id\":123,\"v\":true}\n"
        let bytes = Data(String(repeating: row, count: 24_500).utf8)
        let delegate = try QAEditorDelegate(bytes: bytes)
        delegate.editorSyntaxFileType = .jsonLines
        let editor = VirtualTextEditorView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        editor.editorDelegate = delegate
        editor.layoutSubtreeIfNeeded()
        guard let text = descendant(of: editor, as: NSTextView.self), let storage = text.textStorage else {
            throw QAError.failed("Missing syntax storage")
        }
        let key = LighTxtTheme.resolved(SyntaxPalette.color(for: .key), for: editor.effectiveAppearance)
        for index in [12_000, 24_499, 0] {
            let offset = index * row.utf8.count + 2
            editor.scrollTo(byteRange: Int64(offset)..<Int64(offset + 1))
            let deadline = Date().addingTimeInterval(5)
            while (storage.attribute(.foregroundColor, at: offset, effectiveRange: nil) as? NSColor) != key {
                guard Date() < deadline else { throw QAError.failed("Visible JSON key at byte \(offset) lost its color") }
                pumpRunLoop(for: 0.01)
            }
        }
        var limits = SyntaxLimits(maximumSpans: 2)
        limits.firstHighlightedByte = 14
        let result = ViewportSyntaxHighlighter.highlight(
            Data("select 1; /* still in comment */ select".utf8), as: .sql, limits: limits
        )
        guard result.spans.map(\.kind) == [.comment, .keyword] else {
            throw QAError.failed("Skipping hidden spans lost the preceding lexical state")
        }
    }

    private static func assertComfortScrollerMetrics() throws {
        guard LighTxtComfortScroller.isCompatibleWithOverlayScrollers else {
            throw QAError.failed("Comfort scroller disabled native overlay compatibility")
        }
        for style in [NSScroller.Style.overlay, .legacy] {
            for size in [NSControl.ControlSize.small, .regular] {
                let native = NSScroller.scrollerWidth(for: size, scrollerStyle: style)
                let comfortable = LighTxtComfortScroller.scrollerWidth(
                    for: size,
                    scrollerStyle: style
                )
                guard abs((comfortable - native) - 2) < 0.01 else {
                    throw QAError.failed(
                        "Comfort scroller delta changed for \(style)/\(size): "
                            + "native \(native), comfortable \(comfortable)"
                    )
                }
            }
        }
    }

    private static func captureView(_ view: NSView, to url: URL) throws {
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            throw QAError.failed("Could not create Edit scrolling capture")
        }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else {
            throw QAError.failed("Could not encode Edit scrolling capture")
        }
        try png.write(to: url, options: .atomic)
    }

    private static func descendant<T: NSView>(of root: NSView, as type: T.Type) -> T? {
        if let match = root as? T { return match }
        for child in root.subviews {
            if let match = descendant(of: child, as: type) { return match }
        }
        return nil
    }

    private static func pumpRunLoop(for duration: TimeInterval) {
        let deadline = Date().addingTimeInterval(duration)
        while Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.005))
        }
    }

    private enum QAError: Error, LocalizedError {
        case usage
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .usage:
                "Usage: editor-scroll-qa <exact-fixture> <capture.png>"
            case .failed(let message):
                message
            }
        }
    }
}

@MainActor
private final class QAEditorDelegate: VirtualTextEditorDelegate {
    let engine: FileBackedPieceTable
    var editorAllowsTextMutation = true
    var lastSelection: Range<Int64>?
    private let url: URL

    private let sparsePrefix: Int64
    private(set) var loadedWindows = 0

    init(bytes: Data, sparsePrefix: Int64 = 0) throws {
        self.sparsePrefix = sparsePrefix
        url = FileManager.default.temporaryDirectory.appendingPathComponent("LighTxt-editor-QA-" + UUID().uuidString)
        if sparsePrefix == 0 {
            try bytes.write(to: url)
        } else {
            try Data().write(to: url)
            let file = try FileHandle(forWritingTo: url)
            defer { try? file.close() }
            try file.seek(toOffset: UInt64(sparsePrefix))
            try file.write(contentsOf: bytes)
        }
        engine = try FileBackedPieceTable(opening: url)
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    var editorDocumentByteCount: Int64 { engine.byteCount }
    var editorSyntaxFileType: SyntaxFileType = .markdown
    func editorSnapshot() throws -> DocumentSnapshot { try engine.snapshot() }
    func editorReadBytes(in range: Range<Int64>) throws -> Data { try engine.snapshot().data(in: range) }
    func editorReplaceBytes(in range: Range<Int64>, with replacement: Data) throws {
        try engine.replace(byteRange: range, with: replacement)
    }
    func editorLineLocation(at byteOffset: Int64) -> EditorLineLocation {
        let upper = max(0, min(byteOffset, engine.byteCount))
        let first = min(upper, sparsePrefix)
        let bytes = (try? editorReadBytes(in: first..<upper)) ?? Data()
        var line: Int64 = 1
        var lineStart: Int64 = 0
        for (index, byte) in bytes.enumerated() where byte == 0x0A {
            line += 1
            lineStart = first + Int64(index + 1)
        }
        return EditorLineLocation(
            lineNumber: line,
            lineStartByteOffset: lineStart
        )
    }
    func editorDidCommitEdit(replaced range: Range<Int64>, insertedByteCount: Int64) {}
    func editorSelectionDidChange(byteRange: Range<Int64>, line: Int64, column: Int) { lastSelection = byteRange }
    func editorDidLoadViewport(byteRange: Range<Int64>) { loadedWindows += 1 }
    func editorDidExpose(byteRange: Range<Int64>) {}
    func editorDidDiscoverStructure(
        folds: [SyntaxFoldRange],
        viewportData: Data,
        viewportBaseOffset: Int64
    ) {}
    func editorDidFail(_ error: Error) { fatalError(error.localizedDescription) }
}
#endif
