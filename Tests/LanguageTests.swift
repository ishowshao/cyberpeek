import XCTest
@testable import CyberPeek

final class LanguageTests: XCTestCase {
    func testSystemUsesOnlyThePrimaryLanguage() {
        for id in ["zh", "zh-Hans-CN", "zh-Hant-TW", "zh_HK", "yue-HK"] {
            XCTAssertEqual(LanguageChoice.system.localization(preferredLanguages: [id, "en"]), "zh-Hans")
        }
        for id in ["en-GB", "fr-CN", "ja-JP", "ko-KR"] {
            XCTAssertEqual(LanguageChoice.system.localization(preferredLanguages: [id, "zh-Hans"]), "en")
        }
        XCTAssertEqual(LanguageChoice.system.localization(preferredLanguages: []), "en")
    }

    func testPreferenceSurvivesReinitialization() throws {
        let suite = "CyberPeek-Language-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = LanguageSettings(defaults: defaults)
        XCTAssertEqual(settings.choice, .system)
        for (choice, title) in [(LanguageChoice.english, "Open File…"), (.chinese, "打开文件…")] {
            settings.select(choice)
            let restored = LanguageSettings(defaults: defaults)
            XCTAssertEqual(restored.choice, choice)
            XCTAssertEqual(restored.text("Open File…"), title)
        }
    }

    @MainActor func testLaunchUsesStoredChoiceOrPrimarySystemLanguage() throws {
        let stored = UserDefaults.standard.string(forKey: "interfaceLanguage")
        let choice = stored.flatMap(LanguageChoice.init(rawValue:)) ?? .system
        XCTAssertEqual(LanguageSettings.shared.choice, choice)
        let chinese = choice.localization(preferredLanguages: Locale.preferredLanguages) == "zh-Hans"
        let fileMenu = chinese ? "文件" : "File"
        let languageMenu = chinese ? "语言" : "Language"
        let main = try XCTUnwrap(NSApp.mainMenu)
        XCTAssertNotNil(main.item(withTitle: fileMenu), "Menu titles: \(main.items.map(\.title)); submenus: \(main.items.compactMap { $0.submenu?.title })")
        let submenu = try XCTUnwrap(main.items.first?.submenu?.item(withTitle: languageMenu)?.submenu)
        submenu.update()
        let selected = submenu.items.filter { $0.state == .on }
        XCTAssertEqual(selected.compactMap { $0.representedObject as? String }, [choice.rawValue])
        let workspace = Workbench()
        defer { workspace.cancelWorkspaceJobs(); workspace.window.orderOut(nil) }
        XCTAssertEqual(workspace.side.header.stringValue, chinese ? "资源管理器" : "Explorer")
        XCTAssertEqual(workspace.side.query.placeholderString, chinese ? "搜索工作区" : "Search Workspace")
    }

    @MainActor func testMenuSwitchUpdatesOpenWindowsAndPreservesEdits() throws {
        let settings = LanguageSettings.shared, old = settings.choice
        let stored = UserDefaults.standard.string(forKey: "interfaceLanguage")
        defer {
            settings.select(old)
            if stored == nil { UserDefaults.standard.removeObject(forKey: "interfaceLanguage") }
        }
        func choose(_ choice: LanguageChoice) throws {
            let appMenu = try XCTUnwrap(NSApp.mainMenu?.items.first?.submenu)
            let menu = try XCTUnwrap(appMenu.items.compactMap(\.submenu).first { submenu in
                submenu.items.contains { $0.representedObject as? String == "system" }
            })
            let item = try XCTUnwrap(menu.items.first { $0.representedObject as? String == choice.rawValue })
            XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
        }
        let root = try makeTestWorkspace()
        let file = root.appendingPathComponent("搜索.txt")
        try "original".write(to: file, atomically: true, encoding: .utf8)
        let editorWindow = Workbench(), searchWindow = Workbench()
        defer {
            for workbench in [editorWindow, searchWindow] { workbench.cancelWorkspaceJobs(); workbench.window.orderOut(nil) }
        }
        editorWindow.openFolder(root, remember: false)
        editorWindow.open(.file(file))
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in editorWindow.current != nil }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 5), .completed)
        let doc = try XCTUnwrap(editorWindow.current)
        doc.text.insertText("draft", replacementRange: NSRange(location: 0, length: 8))
        doc.text.setSelectedRange(NSRange(location: 1, length: 2))
        searchWindow.selectSection(.search)
        searchWindow.side.query.stringValue = "搜索"
        for (choice, header, search, menuTitle) in [(LanguageChoice.english, "Explorer", "Search Workspace", "File"),
                                                    (.chinese, "资源管理器", "搜索工作区", "文件")] {
            try choose(choice)
            XCTAssertTrue(NSApp.mainMenu?.items.contains { $0.submenu?.title == menuTitle } == true)
            XCTAssertEqual(editorWindow.side.header.stringValue, header)
            XCTAssertEqual(searchWindow.side.query.placeholderString, search)
            XCTAssertEqual(searchWindow.side.query.stringValue, "搜索")
            XCTAssertTrue(editorWindow.current === doc)
            XCTAssertTrue(doc.dirty)
            XCTAssertEqual(doc.text.string, "draft")
            XCTAssertEqual(doc.text.selectedRange(), NSRange(location: 1, length: 2))
            XCTAssertEqual(doc.title, "搜索.txt")
        }
        try choose(.system)
        XCTAssertEqual(settings.choice, .system)
        let chinese = LanguageChoice.system.localization(preferredLanguages: Locale.preferredLanguages) == "zh-Hans"
        XCTAssertEqual(editorWindow.side.header.stringValue, chinese ? "资源管理器" : "Explorer")
    }
}
