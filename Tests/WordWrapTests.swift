import XCTest
@testable import CyberPeek

final class WordWrapTests: XCTestCase {
    @MainActor func testButtonAndMenuReflowLongLinesAndRememberChoice() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = WordWrapSettings(defaults: defaults)
        let bench = Workbench(wordWrapSettings: settings)
        bench.window.orderFront(nil)
        defer { bench.window.orderOut(nil) }
        let file = try makeTestWorkspace().appendingPathComponent("long.txt")
        let disk = try DiskText(Data((String(repeating: "x", count: 500) + " 目标\r\n第二行").utf8))
        let editor = Editor(url: file, identity: file.path, title: "long.txt", source: disk.text, disk: disk)
        bench.show(editor)
        let clip = editor.scroll.contentView
        let layout = try XCTUnwrap(editor.text.textLayoutManager)
        let content = try XCTUnwrap(layout.textContentManager)
        func rows() throws -> Int {
            bench.window.contentView?.layoutSubtreeIfNeeded()
            layout.ensureLayout(for: content.documentRange)
            return try XCTUnwrap(layout.textLayoutFragment(for: content.documentRange.location)).textLineFragments.count
        }
        let menu = NSMenu()
        settings.addMenuItem(to: menu)
        let item = try XCTUnwrap(menu.item(withTitle: tr("Word Wrap")))
        let button = bench.wordWrapButton
        let up = try XCTUnwrap((button.superview as? NSStackView)?.arrangedSubviews.compactMap { $0 as? NSButton }
            .first { $0.toolTip == tr("Previous Git Change") })
        XCTAssertFalse(settings.isEnabled)
        XCTAssertNotNil(button.image)
        XCTAssertEqual(try rows(), 1)
        XCTAssertLessThan(button.frame.maxX, up.frame.minX)
        editor.go(1, column: 501, matchLength: 2)
        let selection = editor.text.selectedRange()
        XCTAssertGreaterThan(clip.bounds.minX, 0)

        button.performClick(nil)
        menu.update()
        XCTAssertEqual(item.state, .on)
        XCTAssertEqual(button.state, .on)
        XCTAssertTrue(WordWrapSettings(defaults: defaults).isEnabled)
        let wideRows = try rows()
        XCTAssertGreaterThan(wideRows, 1)
        XCTAssertEqual(clip.bounds.minX, 0, accuracy: 0.5)
        XCTAssertFalse(editor.scroll.hasHorizontalScroller)
        XCTAssertEqual(editor.text.frame.width, clip.bounds.width, accuracy: 1)
        XCTAssertEqual(editor.contentLineCount, 2)
        XCTAssertEqual(editor.cursor.line, 1)
        XCTAssertEqual(editor.text.selectedRange(), selection)

        bench.window.setContentSize(NSSize(width: 760, height: 600))
        XCTAssertGreaterThan(try rows(), wideRows)
        editor.go(1, column: 501, matchLength: 2)
        XCTAssertEqual(editor.text.selectedRange(), selection)
        XCTAssertEqual(clip.bounds.minX, 0, accuracy: 0.5)
        XCTAssertEqual(try disk.encoded(editor.text.string), disk.data)
        XCTAssertFalse(editor.dirty)

        let other = Editor(url: file, identity: "diff", title: "Diff", source: disk.text, patch: true)
        bench.show(other)
        XCTAssertFalse(other.scroll.hasHorizontalScroller)
        menu.performActionForItem(at: menu.index(of: item))
        menu.update()
        XCTAssertEqual(item.state, .off)
        XCTAssertEqual(button.state, .off)
        XCTAssertTrue(other.scroll.hasHorizontalScroller)
        bench.show(editor)
        XCTAssertEqual(try rows(), 1)
        editor.go(1, column: 501, matchLength: 2)
        XCTAssertGreaterThan(clip.bounds.minX, 0)

        let viewMenu = try XCTUnwrap(NSApp.mainMenu?.items.compactMap(\.submenu).first { $0.title == tr("View") })
        let shortcut = try XCTUnwrap(viewMenu.item(withTitle: tr("Word Wrap")))
        let originalTarget = shortcut.target
        shortcut.target = settings
        defer { shortcut.target = originalTarget }
        let optionZ = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .option,
            timestamp: 0, windowNumber: bench.window.windowNumber, context: nil, characters: "Ω",
            charactersIgnoringModifiers: "z", isARepeat: false, keyCode: 6))
        bench.window.makeFirstResponder(editor.text)
        bench.window.sendEvent(optionZ)
        XCTAssertTrue(settings.isEnabled)
        XCTAssertEqual(editor.text.string, disk.text)
        XCTAssertEqual(editor.text.selectedRange(), selection)
        XCTAssertFalse(editor.dirty)
    }
}
