import XCTest
@testable import CyberPeek

final class DocumentTests: XCTestCase {
    @MainActor private func tabMenu(_ bench: Workbench, at index: Int, openMenu: Bool = false) throws -> NSMenu {
        bench.window.contentView?.layoutSubtreeIfNeeded()
        let tab = bench.tabs.arrangedSubviews[index]
        let point = tab.convert(NSPoint(x: tab.bounds.midX, y: tab.bounds.midY), to: nil)
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: point, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: bench.window.windowNumber,
            context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        let hit = try XCTUnwrap(tab.hitTest(bench.tabs.convert(point, from: nil)))
        let menu = try XCTUnwrap(hit.menu(for: event))
        if openMenu {
            let shown = expectation(forNotification: NSMenu.didBeginTrackingNotification, object: menu)
            let timer = Timer(timeInterval: 0.3, target: menu, selector: #selector(NSMenu.cancelTracking), userInfo: nil, repeats: false)
            defer { timer.invalidate() }
            RunLoop.main.add(timer, forMode: .eventTracking)
            bench.window.sendEvent(event)
            XCTAssertEqual(XCTWaiter.wait(for: [shown], timeout: 1), .completed)
        }
        return menu
    }

    @MainActor private func openTabs(_ names: [String], in bench: Workbench) async throws {
        let root = try makeTestWorkspace()
        bench.openFolder(root, remember: false)
        bench.window.orderFront(nil)
        for name in names {
            let url = root.appendingPathComponent(name + ".txt")
            try name.write(to: url, atomically: true, encoding: .utf8)
            let opened = expectation(description: name)
            bench.open(.file(url), pin: name != names.last) { opened.fulfill() }
            await fulfillment(of: [opened], timeout: 5)
        }
    }

    @MainActor func testTabContextMenu() async throws {
        let bench = Workbench()
        defer { bench.cancelWorkspaceJobs(); bench.window.orderOut(nil) }
        try await openTabs(["a", "b", "c", "d", "e"], in: bench)
        let docs = bench.documents
        XCTAssertEqual(docs.count, 5)
        let menu = try tabMenu(bench, at: 1, openMenu: true)
        XCTAssertEqual(menu.items.map(\.title), ["Close", "Close Others", "Close Tabs to the Right", "Close All"].map { tr($0) })
        XCTAssertFalse(try tabMenu(bench, at: 4).items[2].isEnabled)
        XCTAssertTrue(bench.activeDocument === docs[4])
        menu.performActionForItem(at: 0)
        XCTAssertEqual(bench.documents, [docs[0], docs[2], docs[3], docs[4]])
        XCTAssertTrue(bench.activeDocument === docs[4])
        try tabMenu(bench, at: 2).performActionForItem(at: 2)
        XCTAssertEqual(bench.documents, [docs[0], docs[2], docs[3]])
        XCTAssertTrue(bench.activeDocument === docs[3])
        try tabMenu(bench, at: 1).performActionForItem(at: 1)
        XCTAssertEqual(bench.documents, [docs[2]])
        XCTAssertTrue(bench.activeDocument === docs[2])
        let last = try tabMenu(bench, at: 0)
        XCTAssertEqual(last.items.map(\.isEnabled), [true, false, false, true])
        last.performActionForItem(at: 3)
        XCTAssertTrue(bench.documents.isEmpty && bench.targets.isEmpty)
        XCTAssertNil(bench.activeDocument)
        XCTAssertTrue(bench.window.isVisible)
    }

    @MainActor func testTabMenuProtectsEdits() async throws {
        let bench = Workbench()
        defer { bench.cancelWorkspaceJobs(); bench.window.orderOut(nil) }
        try await openTabs(["clean", "dirty"], in: bench)
        let editor = try XCTUnwrap(bench.current)
        editor.text.insertText("!", replacementRange: NSRange(location: 5, length: 0))
        XCTAssertTrue(editor.dirty)
        for response in [NSApplication.ModalResponse.alertSecondButtonReturn, .alertFirstButtonReturn] {
            let menu = try tabMenu(bench, at: 0)
            RunLoop.main.perform(inModes: [.modalPanel]) { NSApp.stopModal(withCode: response) }
            menu.performActionForItem(at: 3)
            if response == .alertSecondButtonReturn {
                XCTAssertEqual(bench.documents.count, 2)
                XCTAssertTrue(bench.current === editor && editor.dirty)
                XCTAssertEqual(editor.text.string, "dirty!")
            }
        }
        XCTAssertTrue(bench.documents.isEmpty)
        XCTAssertEqual(try String(contentsOf: editor.url, encoding: .utf8), "dirty!")
    }

    @MainActor func testDraggingSelectionAtHorizontalEdges() async throws {
        let folder = try makeTestWorkspace()
        let file = folder.appendingPathComponent("long.txt")
        try String(repeating: "0123456789 ", count: 400).write(to: file, atomically: true, encoding: .utf8)
        let bench = Workbench()
        defer { bench.cancelWorkspaceJobs(); bench.window.orderOut(nil) }
        bench.window.makeKeyAndOrderFront(nil)
        bench.openFolder(folder, remember: false)
        let opened = expectation(description: "Opened long line")
        bench.open(.file(file)) { opened.fulfill() }
        await fulfillment(of: [opened], timeout: 5)
        let editor = try XCTUnwrap(bench.current)
        editor.setWordWrap(false)
        bench.window.contentView?.layoutSubtreeIfNeeded()
        let clip = editor.scroll.contentView
        let viewport = clip.convert(clip.bounds, to: nil)
        let y = viewport.maxY - 22
        func event(_ type: NSEvent.EventType, _ x: CGFloat) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: y), modifierFlags: [],
                               timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: bench.window.windowNumber,
                               context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
        }
        func drag(from start: CGFloat, to edge: CGFloat) {
            let down = event(.leftMouseDown, start)
            let move = event(.leftMouseDragged, edge)
            let up = event(.leftMouseUp, edge)
            for (delay, input) in [(0.05, move), (0.5, up)] {
                let timer = Timer(fire: Date().addingTimeInterval(delay), interval: 0, repeats: false) { _ in NSApp.postEvent(input, atStart: true) }
                RunLoop.main.add(timer, forMode: .eventTracking)
            }
            editor.text.mouseDown(with: down)
        }
        let initial = editor.text.characterIndexForInsertion(at: editor.text.convert(NSPoint(x: viewport.maxX - 2, y: y), from: nil))
        drag(from: viewport.midX, to: viewport.maxX - 2)
        // A stationary pointer must advance for multiple ticks (one tick moves at most 32 points).
        XCTAssertGreaterThan(clip.bounds.minX, 32)
        XCTAssertGreaterThan(NSMaxRange(editor.text.selectedRange()), initial)
        var bounds = clip.bounds
        bounds.origin.x = viewport.width * 2
        clip.scroll(to: bounds.origin)
        editor.text.setSelectedRange(NSRange(location: 0, length: 0))
        let left = editor.text.characterIndexForInsertion(at: editor.text.convert(NSPoint(x: viewport.minX + 2, y: y), from: nil))
        let previous = clip.bounds.minX
        drag(from: viewport.midX, to: viewport.minX + 2)
        XCTAssertLessThan(clip.bounds.minX, previous - 32)
        XCTAssertLessThan(editor.text.selectedRange().location, left)
        let afterRelease = clip.bounds.minX
        drag(from: viewport.midX, to: viewport.midX + 60)
        XCTAssertEqual(clip.bounds.minX, afterRelease)
    }

    @MainActor func testOpeningNewTabAtLineKeepsFirstColumnVisible() async throws {
        let folder = try makeTestWorkspace()
        let file = folder.appendingPathComponent("source.ts")
        let source = String(repeating: "let n = 1;\n", count: 12) + "\n" + String(repeating: "x", count: 400)
        try source.write(to: file, atomically: true, encoding: .utf8)
        let bench = Workbench()
        defer { bench.cancelWorkspaceJobs(); bench.window.orderOut(nil) }
        bench.window.makeKeyAndOrderFront(nil)
        bench.openFolder(folder, remember: false)
        bench.window.contentView?.layoutSubtreeIfNeeded()

        let opened = expectation(description: "Opened file at line 13")
        bench.open(.file(file), line: 13) { opened.fulfill() }
        await fulfillment(of: [opened], timeout: 5)
        bench.window.contentView?.layoutSubtreeIfNeeded()
        let editor = try XCTUnwrap(bench.current)
        XCTAssertEqual(editor.cursor.line, 13)
        XCTAssertEqual(editor.cursor.column, 1)
        XCTAssertGreaterThan(editor.text.frame.width, editor.scroll.contentView.bounds.width)
        XCTAssertEqual(editor.scroll.contentView.bounds.minX, 0)
    }

    @MainActor func testDeleteUndoRedoUsingEditorKeyboardShortcuts() async throws {
        let folder = try makeTestWorkspace()
        let file = folder.appendingPathComponent("note.txt")
        let original = "保留这一段"
        try original.write(to: file, atomically: true, encoding: .utf8)
        let bench = Workbench()
        defer { bench.cancelWorkspaceJobs(); bench.window.orderOut(nil) }
        if !NSApp.isActive {
            _ = try await NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: .init())
        }
        bench.window.makeKeyAndOrderFront(nil)
        bench.openFolder(folder, remember: false)
        bench.open(.file(file))
        let opened = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            bench.current?.url == file && bench.window.isKeyWindow
        }, object: nil)
        await fulfillment(of: [opened], timeout: 5)
        let editor = try XCTUnwrap(bench.current)
        XCTAssertTrue(bench.window.firstResponder === editor.text)

        func press(_ code: CGKeyCode, modifiers: CGEventFlags = []) throws {
            for down in [true, false] {
                let event = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down))
                event.flags = modifiers
                NSApp.sendEvent(try XCTUnwrap(NSEvent(cgEvent: event)))
            }
        }
        editor.text.setSelectedRange((original as NSString).range(of: "这一段"))
        try press(51) // Delete
        XCTAssertEqual(editor.text.string, "保留")
        XCTAssertTrue(editor.dirty)
        let editMenu = try XCTUnwrap(NSApp.mainMenu?.items.compactMap(\.submenu).first { $0.title == tr("Edit") })
        editMenu.update()
        let undo = try XCTUnwrap(editMenu.items.first { $0.action == #selector(SourceTextView.undo(_:)) })
        let redo = try XCTUnwrap(editMenu.items.first { $0.action == #selector(SourceTextView.redo(_:)) })
        XCTAssertTrue(undo.isEnabled)
        XCTAssertFalse(redo.isEnabled)
        try press(6, modifiers: .maskCommand) // ⌘Z
        XCTAssertEqual(editor.text.string, original)
        XCTAssertFalse(editor.dirty)
        editMenu.update()
        XCTAssertTrue(redo.isEnabled)
        try press(6, modifiers: [.maskCommand, .maskShift]) // ⇧⌘Z
        XCTAssertEqual(editor.text.string, "保留")
        XCTAssertTrue(editor.dirty)
    }

    @MainActor private func showText(_ source: String, filename: String = "sample.txt") throws -> (Editor, NSWindow) {
        let file = try makeTestWorkspace().appendingPathComponent(filename)
        let disk = try DiskText(Data(source.utf8))
        let editor = Editor(url: file, identity: file.path, title: file.lastPathComponent, source: source, disk: disk)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = editor.view
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(editor.text)
        editor.view.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        return (editor, window)
    }

    @MainActor func testMarkdownKeepsStylesWhileEditingAndRecolorsOffscreenFence() throws {
        let lines = String(repeating: "let x = 42\n", count: 4_000)
        let source = "Intro\n# Heading\n```swift\n" + lines + "```\n"
        let (editor, window) = try showText(source, filename: "fence.md")
        defer { window.orderOut(nil) }
        let storage = try XCTUnwrap(editor.text.textStorage)
        func hasColor(_ color: NSColor, at index: Int) -> Bool {
            storage.attribute(.foregroundColor, at: index, effectiveRange: nil) as? NSColor == color
        }
        func waitFor(_ condition: @escaping () -> Bool) {
            let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 4), .completed)
        }
        let headingEnd = (source as NSString).range(of: "Heading").upperBound - 1
        waitFor { hasColor(Palette.blue, at: headingEnd) }
        editor.text.insertText("x", replacementRange: NSRange(location: 1, length: 0))
        for _ in 0..<10 {
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.004))
            XCTAssertTrue(hasColor(Palette.blue, at: headingEnd + 1))
        }
        let language = (storage.string as NSString).range(of: "swift")
        editor.text.insertText("unknown", replacementRange: language)
        editor.go(3_000)
        let keyword = editor.text.selectedRange().location
        waitFor { hasColor(Palette.syntax[2], at: keyword) }
        editor.text.insertText("swift", replacementRange: NSRange(location: language.location, length: 7))
        editor.go(3_000)
        waitFor { hasColor(Palette.syntax[4], at: editor.text.selectedRange().location) }
    }

    @MainActor func testLineIndexTracksUTF16EditsAndUndo() throws {
        let (editor, window) = try showText("🍓a\n中\nend\n")
        defer { window.orderOut(nil) }
        func checkIndex() {
            var line = 1
            for (offset, unit) in editor.text.string.utf16.enumerated() {
                XCTAssertEqual(editor.lineNumber(at: offset), line)
                if unit == 10 { line += 1 }
            }
            XCTAssertEqual(editor.lineNumber(at: editor.text.string.utf16.count), line)
        }
        for (range, replacement) in [(NSRange(location: 4, length: 2), "新\n🍓\n"),
                                     (NSRange(location: 2, length: 6), ""),
                                     (NSRange(location: 0, length: 0), "\n前\n")] {
            editor.text.insertText(replacement, replacementRange: range)
            checkIndex()
        }
        editor.text.undoManager?.undo()
        checkIndex()
        editor.text.undoManager?.redo()
        checkIndex()
    }

    func testCodeViewportMatchesFullTokensAcrossEdits() throws {
        let fixtures = [
            ("swift", "/* 🍓\ncomment\n*/\nlet value = 42"),
            ("ts", "const name = `first\nsecond`;\nfunction f() { return 42 }"),
            ("tsx", "const node = <span title=\"test\">hello</span>"),
            ("js", "/* comment */ const n = 42"),
            ("json", "{\"🍓name\": \"string\", \"count\": 42}"),
            ("py", "s = \"\"\"first\nsecond\"\"\"\nprint(42)"),
            ("c", "/* first\nsecond */ int n = 42;"),
            ("sh", "echo \"first\nsecond\" # comment")
        ]
        for (ext, body) in fixtures {
            let parser = try XCTUnwrap(vs_create(ext))
            defer { vs_destroy(parser) }
            for prefix in ["", "\n\n"] {
                let units = Array((prefix + body).utf16)
                units.withUnsafeBufferPointer { vs_parse(parser, $0.baseAddress, UInt32($0.count)) }
                func colors(_ range: Range<Int>) -> [UInt8] {
                    var count: UInt32 = 0
                    let ptr = vs_tokens(parser, UInt32(range.lowerBound), UInt32(range.upperBound), &count)
                    var ink = Array(repeating: UInt8(0), count: units.count)
                    for token in UnsafeBufferPointer(start: ptr, count: Int(count)) {
                        let offsets = Int(token.start)..<Int(token.start + token.length)
                        XCTAssertTrue(range.contains(offsets.lowerBound) && offsets.upperBound <= range.upperBound, ext)
                        for i in offsets { ink[i] = token.color }
                    }
                    return ink
                }
                let full = colors(units.indices)
                XCTAssertTrue(full.contains { $0 != 0 }, ext)
                for start in units.indices {
                    let range = start..<min(start + 7, units.count)
                    XCTAssertEqual(colors(range)[range], full[range], "\(ext) at \(start)")
                }
            }
        }
    }

    @MainActor func testCodeViewportFollowsRapidJumpsAndCommentEdits() throws {
        let body = String(repeating: "const value = 42;\n", count: 8_000)
        let (editor, window) = try showText("/*\n" + body + "*/\n", filename: "large.ts")
        defer { window.orderOut(nil) }
        let storage = try XCTUnwrap(editor.text.textStorage)
        func jumpAndCheck(_ color: NSColor) {
            for line in [500, 7_900, 120, 4_000, 7_000] { editor.go(line) }
            let offset = editor.text.selectedRange().location
            let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                storage.attribute(.foregroundColor, at: offset, effectiveRange: nil) as? NSColor == color
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 5), .completed)
        }
        jumpAndCheck(Palette.syntax[1])
        editor.text.insertText("//", replacementRange: NSRange(location: 0, length: 2))
        jumpAndCheck(Palette.syntax[4])
    }

    @MainActor func testJSONColorsObjectKeysAndValues() throws {
        let source = #"{"name":"name","items":[{"转义\"🔑":"x:y"},"array",42,true,null]}"#
        let (editor, window) = try showText(source, filename: "sample.json")
        defer { window.orderOut(nil) }
        let storage = try XCTUnwrap(editor.text.textStorage)
        let value = Palette.syntax[2], literal = Palette.syntax[3]
        let painted = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let offset = (source as NSString).range(of: "array").location
            return storage.attribute(.foregroundColor, at: offset, effectiveRange: nil) as? NSColor == value
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [painted], timeout: 3), .completed)

        var strings: [String] = [], colors: [NSColor] = []
        storage.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: storage.length)) { color, range, _ in
            guard let color = color as? NSColor, color != Palette.text else { return }
            strings.append((source as NSString).substring(with: range))
            colors.append(color)
        }
        XCTAssertEqual(strings, [#""name""#, #""name""#, #""items""#, #""转义\"🔑""#,
                                 #""x:y""#, #""array""#, "42", "true", "null"])
        XCTAssertEqual(colors, [Palette.blue, value, Palette.blue, Palette.blue, value, value, literal, literal, literal])
    }

    @MainActor func testScrollingKeepsOverlayStyleWhenAppKitRequestsLegacyScrollers() throws {
        let (editor, window) = try showText(String(repeating: String(repeating: "x", count: 200) + "\n", count: 60))
        defer { window.orderOut(nil) }
        let list = resultScroll(NSTableView())
        for scroll in [editor.scroll as NSScrollView, list] {
            XCTAssertEqual(scroll.scrollerStyle, .overlay)
            scroll.scrollerStyle = .legacy
            XCTAssertEqual(scroll.scrollerStyle, .overlay)
            XCTAssertEqual(scroll.verticalScroller?.scrollerStyle, .overlay)
        }
        XCTAssertEqual(editor.scroll.horizontalScroller?.scrollerStyle, .overlay)
    }

    @MainActor func testFirstScreenLeavesDistantTextUnlaid() throws {
        let source = String(repeating: "A line of text\n", count: 8_000)
        let (editor, window) = try showText(source)
        defer { window.orderOut(nil) }
        let layout = try XCTUnwrap(editor.text.textLayoutManager)
        let content = try XCTUnwrap(layout.textContentManager)
        layout.textViewportLayoutController.layoutViewport()
        XCTAssertEqual(layout.textLayoutFragment(for: content.documentRange.location)?.state, .layoutAvailable)
        let middle = try XCTUnwrap(content.location(content.documentRange.location, offsetBy: source.utf16.count / 2))
        XCTAssertNotEqual(layout.textLayoutFragment(for: middle)?.state, .layoutAvailable)
    }

    @MainActor func testPartiallyScrolledLineStaysBelowBreadcrumbs() throws {
        let (editor, window) = try showText(String(repeating: "sample\n", count: 100))
        defer { window.orderOut(nil) }
        let host = NSView(frame: editor.view.bounds)
        window.contentView = host
        host.place(editor.view, inset: 32)
        host.layoutSubtreeIfNeeded()
        let gutter = NSRect(x: editor.view.frame.minX, y: editor.view.frame.maxY,
                            width: editor.scroll.frame.minX, height: 28)
        func snapshot() throws -> Data {
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let scale = CGFloat(bitmap.pixelsWide) / host.bounds.width
            let area = NSRect(x: gutter.minX * scale, y: (host.bounds.height - gutter.maxY) * scale,
                              width: gutter.width * scale, height: gutter.height * scale)
            let image = try XCTUnwrap(bitmap.cgImage?.cropping(to: area))
            return try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        }
        let before = try snapshot()
        let clip = editor.scroll.contentView
        clip.scroll(to: NSPoint(x: 0, y: editor.text.textContainerOrigin.y + 12))
        editor.text.textLayoutManager?.textViewportLayoutController.layoutViewport()
        XCTAssertGreaterThan(clip.bounds.minY, editor.text.textContainerOrigin.y)
        XCTAssertEqual(try snapshot(), before)
    }

    @MainActor func testOffscreenLinesDoNotChangeFirstLineNumber() throws {
        func firstLineNumber(lineCount: Int) throws -> Data {
            let folder = try makeTestWorkspace()
            let file = folder.appendingPathComponent("Sample.swift")
            // Long lines make the horizontal scroller appear while first-screen layout is settling.
            let lines = (0..<lineCount).map { line in
                let value = String(repeating: "x", count: line.isMultiple(of: 10) ? 160 : 20)
                return "let v = \"\(value)\""
            }
            try ("import AppKit\n" + lines.joined(separator: "\n")).write(to: file, atomically: true, encoding: .utf8)
            let bench = Workbench()
            defer { bench.cancelWorkspaceJobs(); bench.window.orderOut(nil) }
            bench.window.makeKeyAndOrderFront(nil)
            bench.openFolder(folder, remember: false)
            bench.open(.file(file))
            let painted = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                bench.current?.text.textStorage?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor == Palette.syntax[4]
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [painted], timeout: 3), .completed)
            let editor = try XCTUnwrap(bench.current)
            let top = editor.scroll.frame.maxY - editor.text.textContainerInset.height
            let rect = NSRect(x: 0, y: top - 20, width: editor.scroll.frame.minX, height: 20)
            let bitmap = try XCTUnwrap(editor.view.bitmapImageRepForCachingDisplay(in: rect))
            editor.view.cacheDisplay(in: rect, to: bitmap)
            return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        }
        let short = try firstLineNumber(lineCount: 3)
        XCTAssertEqual(try firstLineNumber(lineCount: 253), short)
    }

    @MainActor func testSearchResultShowsAsMuchOfLineStartAsFits() throws {
        let folder = try makeTestWorkspace(), name = "sample.txt"
        let file = folder.appendingPathComponent(name)
        let line = String(repeating: "a", count: 16) + "near" + "\t🍓中文" + String(repeating: "a", count: 200) + "far"
            + String(repeating: "z", count: 180)
        let prefix = String(repeating: "short\n", count: 180)
        try (prefix + line).write(to: file, atomically: true, encoding: .utf8)
        let bench = Workbench()
        defer { bench.cancelWorkspaceJobs(); bench.window.orderOut(nil) }
        bench.window.makeKeyAndOrderFront(nil)
        bench.openFolder(folder, remember: false)
        bench.selectSection(.search)
        func openHit(_ range: NSRange) {
            let hit = SearchHit(path: name, line: 181, excerpt: line, column: range.location, length: range.length)
            bench.side.onOpen?(.searchHit(hit), false)
        }
        let near = (line as NSString).range(of: "near"), far = (line as NSString).range(of: "far")
        openHit(far) // First activation loads the document asynchronously.
        let opened = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in bench.current?.url == file }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [opened], timeout: 5), .completed)
        let editor = try XCTUnwrap(bench.current), clip = editor.scroll.contentView
        func selectionRect(_ local: NSRange, at sourceLine: UInt = #line) -> NSRect {
            bench.window.displayIfNeeded()
            let range = NSRange(location: prefix.utf16.count + local.location, length: local.length)
            XCTAssertEqual(editor.text.selectedRange(), range, line: sourceLine)
            let screen = editor.text.firstRect(forCharacterRange: range, actualRange: nil)
            let rect = editor.text.convert(bench.window.convertFromScreen(screen), from: nil)
            XCTAssertGreaterThan(rect.height, 0, line: sourceLine)
            XCTAssertTrue(clip.bounds.minY <= rect.midY && rect.midY <= clip.bounds.maxY, line: sourceLine)
            return rect
        }

        let farRect = selectionRect(far)
        XCTAssertEqual(clip.bounds.maxX, farRect.maxX, accuracy: 1)
        XCTAssertLessThanOrEqual(clip.bounds.minX, farRect.minX)
        clip.scroll(to: NSPoint(x: 100, y: clip.bounds.minY))
        openHit(near) // Already visible at x=100, but also visible at the line start.
        let nearRect = selectionRect(near)
        XCTAssertEqual(clip.bounds.minX, 0, accuracy: 0.5)
        XCTAssertLessThan(nearRect.maxX, clip.bounds.maxX)

        // Straddle the right edge: some of the match already fits at the origin.
        let edge = editor.text.characterIndexForInsertion(at: NSPoint(x: clip.bounds.maxX, y: nearRect.midY))
        let partial = NSRange(location: edge - prefix.utf16.count - 2, length: 12)
        openHit(partial)
        let partialRect = selectionRect(partial)
        XCTAssertGreaterThan(clip.bounds.minX, 0)
        XCTAssertEqual(clip.bounds.maxX, partialRect.maxX, accuracy: 1)

        let caret = NSRange(location: far.location, length: 0)
        openHit(caret)
        let caretRect = selectionRect(caret)
        XCTAssertEqual(clip.bounds.maxX, caretRect.minX, accuracy: 1)
        let oversized = (line as NSString).range(of: String(repeating: "z", count: 180))
        openHit(oversized)
        let wideRect = selectionRect(oversized)
        XCTAssertEqual(clip.bounds.minX, wideRect.minX, accuracy: 1)
    }

    @MainActor func testScrolledSelectionAndMarkedTextUseVisibleCoordinates() throws {
        let precedingLines = String(repeating: "短行\n", count: 2_000)
        let prefix = String(repeating: "a", count: 150) + "🍓"
        let source = precedingLines + prefix + "目标\n"
        let (editor, window) = try showText(source)
        defer { window.orderOut(nil) }
        let text = editor.text
        let target = (source as NSString).range(of: "目标")
        editor.go(2_001, column: prefix.utf16.count, matchLength: target.length)
        XCTAssertEqual(text.selectedRange(), target)
        XCTAssertEqual(editor.cursor.line, 2_001)

        // The input method requests a screen rect; mouse hit-testing uses view coordinates.
        func checkGeometry(_ range: NSRange) {
            let rect = text.firstRect(forCharacterRange: range, actualRange: nil)
            let point = text.convert(window.convertPoint(fromScreen: NSPoint(x: rect.minX + 1, y: rect.midY)), from: nil)
            XCTAssertGreaterThan(rect.height, 0)
            XCTAssertTrue(text.visibleRect.contains(point))
            XCTAssertEqual(text.characterIndexForInsertion(at: point), range.location)
        }
        checkGeometry(target)
        XCTAssertGreaterThan(editor.scroll.contentView.bounds.minX, 0)
        XCTAssertGreaterThan(editor.scroll.contentView.bounds.minY, 0)

        text.setMarkedText("拼音", selectedRange: NSRange(location: 2, length: 0), replacementRange: target)
        XCTAssertEqual(text.markedRange(), target)
        checkGeometry(text.markedRange())
        text.insertText("中文", replacementRange: text.markedRange())
        XCTAssertFalse(text.hasMarkedText())
        XCTAssertTrue(text.string.hasSuffix("中文\n"))

        editor.go(1)
        checkGeometry(NSRange(location: 0, length: 1))
    }

    @MainActor func testCopyRelativePathFromBreadcrumbAndOtherTreeRow() throws {
        let root = try makeTestWorkspace()
        let folder = root.appendingPathComponent("源码 目录")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let active = folder.appendingPathComponent("main.swift")
        let other = folder.appendingPathComponent("说明 #1.md")
        try Data().write(to: active)
        try Data().write(to: other)

        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let workbench = Workbench(pathPasteboard: board)
        workbench.root = root
        workbench.side.reset(root)
        workbench.open(.file(active))
        let opened = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            workbench.current != nil
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [opened], timeout: 3), .completed)
        workbench.window.contentView?.layoutSubtreeIfNeeded()

        func descendant<T: NSView>(_ type: T.Type, in parent: NSView) -> T? {
            if let found = parent as? T { return found }
            return parent.subviews.lazy.compactMap { descendant(type, in: $0) }.first
        }
        let button = try XCTUnwrap(descendant(NSButton.self, in: workbench.crumbBar))
        button.performClick(nil)
        XCTAssertEqual(board.string(forType: .string), "源码 目录/main.swift")
        let outline = try XCTUnwrap(descendant(NSOutlineView.self, in: workbench.side.view))
        let row = try XCTUnwrap((0..<outline.numberOfRows).first {
            (outline.item(atRow: $0) as? SideNode)?.name == other.lastPathComponent
        })
        XCTAssertNotEqual(outline.selectedRow, row)
        let rect = outline.rect(ofRow: row)
        let point = outline.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: point,
            modifierFlags: [], timestamp: 0, windowNumber: workbench.window.windowNumber,
            context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        let menu = try XCTUnwrap(outline.menu(for: event))
        let item = try XCTUnwrap(menu.item(withTitle: tr("Copy Relative Path")))
        menu.performActionForItem(at: menu.index(of: item))
        XCTAssertEqual(board.string(forType: .string), "源码 目录/说明 #1.md")
        XCTAssertEqual(workbench.current?.url.lastPathComponent, active.lastPathComponent)
    }

    func testUTF16AndCRLFRoundTrip() throws {
        let string = "第一行\r\n🍓 second\r\n"
        let data = Data([0xff,0xfe]) + (try XCTUnwrap(string.data(using:.utf16LittleEndian)))
        let disk = try DiskText(data)
        XCTAssertTrue(disk.crlf)
        XCTAssertEqual(disk.text,"第一行\n🍓 second\n")
        XCTAssertEqual(try disk.encoded(disk.text),data)
    }

    @MainActor func testExternalSaveConflictPreservesBothVersions() throws {
        let folder = try makeTestWorkspace()
        let file = folder.appendingPathComponent("sample.txt")
        try Data("base\n".utf8).write(to:file)
        let base = try DiskText.read(file)
        let editor = Editor(url:file,identity:file.path,title:"sample",source:base.text,disk:base)
        editor.text.insertText("local",replacementRange:NSRange(location:0,length:4))
        XCTAssertTrue(editor.dirty)
        try Data("agent\n".utf8).write(to:file,options:.atomic)
        XCTAssertThrowsError(try editor.save())
        XCTAssertTrue(editor.conflict)
        XCTAssertEqual(editor.text.string,"local\n")
        XCTAssertEqual(try DiskText.read(file).text,"agent\n")
    }

    @MainActor func testSwiftKeywordHasVisibleColor() throws {
        let file = try makeTestWorkspace().appendingPathComponent("example.swift")
        let disk = try DiskText(Data("func hello() {}\n".utf8))
        let editor = Editor(url:file,identity:file.path,title:"example",source:disk.text,disk:disk)
        let window = NSWindow(contentRect:NSRect(x:0,y:0,width:520,height:240),styleMask:[.borderless],backing:.buffered,defer:false)
        window.contentView = editor.view
        window.contentView?.layoutSubtreeIfNeeded()
        let painted = NSPredicate { _, _ in
            editor.text.textStorage?.attribute(.foregroundColor,at:0,effectiveRange:nil) as? NSColor == Palette.syntax[4]
        }
        let expectation = XCTNSPredicateExpectation(predicate:painted,object:nil)
        XCTAssertEqual(XCTWaiter.wait(for:[expectation],timeout:3),.completed)
    }

    func testSearchReturnsUTF16SelectionAfterEmoji() throws {
        let folder = try makeTestWorkspace()
        try "🍓中文 search here\n".write(to:folder.appendingPathComponent("test.txt"),atomically:true,encoding:.utf8)
        var hits = [SearchHit]()
        try WorkspaceSearch.find("search",in:folder,job:ShellJob()) { hits += $0 }
        XCTAssertEqual(hits.count,1)
        XCTAssertEqual(hits.first?.column,5)
        XCTAssertEqual(hits.first?.length,6)
    }
}
