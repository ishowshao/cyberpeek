import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    private(set) var workbenches: [Workbench] = []
    var activeWorkbench: Workbench? {
        var window = NSApp.keyWindow
        while let candidate = window {
            if let owner = workbenches.first(where: { $0.window === candidate }) { return owner }
            window = candidate.sheetParent ?? candidate.parent
        }
        if let main = workbenches.first(where: { $0.window === NSApp.mainWindow }) { return main }
        // An open event can arrive before the app has a key or main window.
        for window in NSApp.orderedWindows {
            if let owner = workbenches.first(where: { $0.window === window }) { return owner }
        }
        return workbenches.last
    }
    private var pending = [URL]()
    private var launched = false
    private var rememberFolders = true
    private let sessionKey = "workspaceSession.v1"
    private let lastWindowLayoutKey = "lastWindowLayout"
    private let lastWindowFrameKey = "lastWindowFrame"
    private let lastSidebarWidthKey = "lastSidebarWidth"
    private var quitting = false
    private var waitingForFullScreenExit = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        let app = NSApplication.shared
        installMenu()
        NotificationCenter.default.addObserver(self, selector: #selector(installMenu), name: LanguageSettings.didChange, object: LanguageSettings.shared)
        NotificationCenter.default.addObserver(self, selector: #selector(systemLanguageChanged), name: NSLocale.currentLocaleDidChangeNotification, object: nil)
        launched = true
        let environment = ProcessInfo.processInfo.environment
        rememberFolders = environment["CYBERPEEK_TEST_WORKSPACE"] == nil
            && environment["XCTestConfigurationFilePath"] == nil && environment["XCTestBundlePath"] == nil
        let defaults = UserDefaults.standard
        let saved = rememberFolders ? defaults.data(forKey: sessionKey).flatMap { try? JSONDecoder().decode([WorkspaceSession].self, from: $0) } : nil
        for session in saved ?? [] where session.folder.isFileURL &&
            (try? session.folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            let bench = makeWorkbench(restoring: session.windowLayout, inheritFromActive: false)
            bench.openFolder(session.folder, remember: false)
            bench.restoreSession(session)
            bench.showRestoredWindow()
        }
        let initial: Workbench
        if let first = workbenches.first {
            initial = first
        } else {
            let layout = rememberFolders ? defaults.data(forKey: lastWindowLayoutKey).flatMap { try? JSONDecoder().decode(WindowLayout.self, from: $0) } : nil
            initial = makeWorkbench(restoring: layout, inheritFromActive: false)
            if rememberFolders, !initial.restoreWindowLayout(layout) {
                if let frame = defaults.string(forKey: lastWindowFrameKey) { initial.window.setFrame(from: frame) }
                if let width = defaults.object(forKey: lastSidebarWidthKey) as? NSNumber { initial.setSidebarWidth(CGFloat(width.doubleValue)) }
            }
            initial.showRestoredWindow()
        }
        app.activate(ignoringOtherApps:true)
        if let fixture = environment["CYBERPEEK_TEST_WORKSPACE"] {
            initial.openFolder(URL(fileURLWithPath: fixture), remember: false)
            return
        }
        // A test runner without the scheme's fixture starts with an empty window.
        guard rememberFolders else { return }
        let urls = pending.isEmpty ? Self.fileArguments(CommandLine.arguments.dropFirst()) : pending
        pending.removeAll()
        if !urls.isEmpty { open(urls) }
        else if saved == nil, let last = defaults.string(forKey:"lastFolder"), last != "/" {
            initial.openFolder(URL(fileURLWithPath:last), remember: false)
        }
    }
    static func fileArguments(_ arguments: ArraySlice<String>) -> [URL] {
        var urls: [URL] = [], options = true, skipValue = false
        for argument in arguments {
            if options && argument == "--" { options = false; skipValue = false; continue }
            if options && argument.hasPrefix("-") {
                // AppKit and XCTest supply defaults as key/value pairs, e.g. -ApplePersistenceIgnoreState YES.
                skipValue = !argument.hasPrefix("-psn_") && !argument.contains("=")
                continue
            }
            if skipValue { skipValue = false; continue }
            if !argument.isEmpty { urls.append(URL(fileURLWithPath: argument)) }
        }
        return urls
    }
    func application(_ application: NSApplication, open urls: [URL]) {
        if launched { open(urls) } else { pending.append(contentsOf: urls) }
    }
    private func makeWorkbench(restoring layout: WindowLayout? = nil, inheritFromActive: Bool = true) -> Workbench {
        let current = inheritFromActive ? activeWorkbench : nil
        let bench = Workbench(screen: layout?.destinationScreen() ?? current?.window.screen)
        if let current {
            current.captureWindowLayout()
            if let screen = current.window.screen, let display = WindowDisplay(screen),
               let placement = current.windowLayout.displays[display.id] {
                bench.window.setFrame(placement.frame(on: display), display: false)
            } else {
                bench.window.setFrame(from: current.savedWindowFrame)
            }
            let frame = bench.window.frame
            bench.window.cascadeTopLeft(from: NSPoint(x: frame.minX + 22, y: frame.maxY - 22))
            bench.setSidebarWidth(current.sidebarWidth)
        }
        bench.onOpenFolder = { [weak self, weak bench] url in self?.open([url], from: bench) }
        bench.onClose = { [weak self] owner in
            guard let self else { return }
            // Closing the last window also quits the app.
            if !self.quitting, self.workbenches.count == 1 { self.saveSession([owner]) }
            self.workbenches.removeAll { $0 === owner }
        }
        workbenches.append(bench)
        return bench
    }
    private func focus(_ bench: Workbench) {
        if bench.window.isMiniaturized { bench.window.deminiaturize(nil) }
        bench.window.makeKeyAndOrderFront(nil)
        if !NSApp.isActive { NSApp.activate() }
    }
    private func workspace(for folder: URL, from source: Workbench?) -> Workbench {
        if let existing = workbenches.first(where: { $0.root?.path == folder.path }) { return existing }
        let bench: Workbench
        if let source, source.root == nil { bench = source }
        else { bench = workbenches.last(where: { $0.root == nil }) ?? makeWorkbench() }
        bench.openFolder(folder, remember: rememberFolders)
        return bench
    }
    private func open(_ urls: [URL], from source: Workbench? = nil) {
        let source = source ?? activeWorkbench
        var files = [URL]()
        // Establish explicitly requested workspaces before assigning files from the same Finder event.
        for url in urls where url.isFileURL {
            let url = url.resolvingSymlinksInPath().standardizedFileURL
            guard let type = try? url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey]) else { continue }
            if type.isDirectory == true { focus(workspace(for: url, from: source)) }
            else if type.isRegularFile == true { files.append(url) }
        }
        for file in files {
            let path = file.pathComponents
            let owners = workbenches.filter { $0.root.map { path.starts(with: $0.pathComponents) } == true }
            let bench = owners.max { ($0.root?.pathComponents.count ?? 0) < ($1.root?.pathComponents.count ?? 0) }
                ?? workspace(for: file.deletingLastPathComponent(), from: source)
            focus(bench)
            bench.enqueueFile(file)
        }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationDidBecomeActive(_ notification: Notification) {
        systemLanguageChanged()
        // An external Git command may update an index outside the monitored workspace folder.
        activeWorkbench?.scheduleFocusGitRefresh()
    }
    func applicationWillTerminate(_ notification: Notification) { workbenches.forEach { $0.cancelWorkspaceJobs() } }
    private func saveSession(_ windows: [Workbench]) {
        guard rememberFolders, let last = windows.last else { return }
        let defaults = UserDefaults.standard
        last.captureWindowLayout()
        if let data = try? JSONEncoder().encode(last.windowLayout) { defaults.set(data, forKey: lastWindowLayoutKey) }
        defaults.set(last.savedWindowFrame, forKey: lastWindowFrameKey)
        defaults.set(Double(last.sidebarWidth), forKey: lastSidebarWidthKey)
        if let data = try? JSONEncoder().encode(windows.compactMap(\.session)) { defaults.set(data, forKey: sessionKey) }
        windows.forEach { $0.logSavedWindowPlacement() }
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if quitting { return waitingForFullScreenExit ? .terminateLater : .terminateNow }
        // Restore the frontmost workspace last. Save prompts can change the key window.
        let front = activeWorkbench
        let windows = workbenches.filter { $0 !== front } + [front].compactMap { $0 }
        for bench in workbenches where bench.documents.contains(where: \.dirty) {
            focus(bench)
            if !bench.documents.allSatisfy({ bench.confirmClosing($0) }) { return .terminateCancel }
        }
        saveSession(windows)
        quitting = true
        guard windows.contains(where: { $0.window.styleMask.contains(.fullScreen) }) else { return .terminateNow }
        // Complete the native Space transition before the process exits. Otherwise
        // disconnecting and reconnecting the display can reopen an empty fullscreen Space.
        waitingForFullScreenExit = true
        DispatchQueue.main.async {
            Self.leaveFullScreenForQuit(windows[...]) {
                self.waitingForFullScreenExit = false
                sender.reply(toApplicationShouldTerminate: true)
            }
        }
        return .terminateLater
    }

    static func leaveFullScreenForQuit(_ remaining: ArraySlice<Workbench>, completion: @escaping () -> Void) {
        guard let index = remaining.firstIndex(where: { $0.window.styleMask.contains(.fullScreen) }) else {
            completion()
            return
        }
        let bench = remaining[index]
        // AppKit may drop a transition callback if the screen disappears during Quit.
        let timeout = DispatchWorkItem { [weak bench] in bench?.completeFullScreenExitForQuit() }
        bench.onLeavingFullScreenForQuit = {
            timeout.cancel()
            let rest = remaining.suffix(from: remaining.index(after: index))
            DispatchQueue.main.async { leaveFullScreenForQuit(rest, completion: completion) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: timeout)
        if !bench.exitingFullScreen { bench.window.toggleFullScreen(nil) }
    }

    @objc func newWindow() { focus(makeWorkbench()) }
    @objc func closeWindow() { activeWorkbench?.window.performClose(nil) }
    @objc func folder() { activeWorkbench?.chooseFolder() }
    @objc func file() {
        guard let bench = activeWorkbench else { return }
        let panel = NSOpenPanel()
        panel.prompt = tr("Open")
        panel.allowsMultipleSelection = true
        panel.beginSheetModal(for:bench.window) { result in if result == .OK { self.open(panel.urls, from: bench) } }
    }
    @objc func save() { activeWorkbench?.save() }
    @objc func copyFile() { activeWorkbench?.saveCopy() }
    @objc func closeTab() {
        guard let bench = activeWorkbench else { return }
        if let doc = bench.activeDocument { bench.close(doc) } else { bench.window.performClose(nil) }
    }
    @objc func quickOpen() { activeWorkbench?.quickOpen() }
    @objc func files() { activeWorkbench?.selectSection(.files) }
    @objc func search() { activeWorkbench?.selectSection(.search) }
    @objc func git() { activeWorkbench?.selectSection(.git) }
    @objc func toggleSidebar() { activeWorkbench?.toggleSidebar() }
    @objc func back() { activeWorkbench?.navigate(backwards:true) }
    @objc func forward() { activeWorkbench?.navigate(backwards:false) }
    @objc func find(_ sender: NSMenuItem) {
        guard let workbench = activeWorkbench, let editor = workbench.current else { return }
        if editor.showsSVGPreview { editor.showsSVGPreview = false; workbench.show(editor) }
        let view = editor.text
        workbench.window.makeFirstResponder(view)
        view.performTextFinderAction(sender)
    }
    @objc private func systemLanguageChanged() {
        if Thread.isMainThread { LanguageSettings.shared.systemLanguageChanged() }
        else { DispatchQueue.main.async { LanguageSettings.shared.systemLanguageChanged() } }
    }

    @objc private func installMenu() {
        let main = NSMenu()
        func menu(_ title: String) -> NSMenu {
            let header = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let menu = NSMenu(title: title)
            main.addItem(header)
            header.submenu = menu
            return menu
        }
        @discardableResult func item(_ m: NSMenu,_ title: String,_ action: Selector,_ key: String = "",
                                    _ mods: NSEvent.ModifierFlags = [.command],_ target: AnyObject? = nil) -> NSMenuItem {
            let i = NSMenuItem(title:title,action:action,keyEquivalent:key); i.keyEquivalentModifierMask = mods; i.target = target; m.addItem(i); return i
        }
        let app = menu("CyberPeek")
        item(app,tr("About CyberPeek"),#selector(NSApplication.orderFrontStandardAboutPanel(_:)))
        app.addItem(.separator())
        LanguageSettings.shared.addMenu(to: app)
        app.addItem(.separator())
        item(app,tr("Hide CyberPeek"),#selector(NSApplication.hide(_:)),"h")
        item(app,tr("Quit CyberPeek"),#selector(NSApplication.terminate(_:)),"q")
        let fileMenu = menu(tr("File"))
        item(fileMenu,tr("New Window"),#selector(newWindow),"n",.command,self)
        item(fileMenu,tr("Open File…"),#selector(file),"o",.command,self); item(fileMenu,tr("Open Folder…"),#selector(folder),"o",[.command,.shift],self)
        item(fileMenu,tr("Quick Open…"),#selector(quickOpen),"p",.command,self)
        fileMenu.addItem(.separator()); item(fileMenu,tr("Save"),#selector(save),"s",.command,self); item(fileMenu,tr("Save a Copy…"),#selector(copyFile),"s",[.command,.shift],self); item(fileMenu,tr("Close Tab"),#selector(closeTab),"w",.command,self)
        item(fileMenu,tr("Close Window"),#selector(closeWindow),"w",[.command,.shift],self)
        let edit = menu(tr("Edit"))
        item(edit,tr("Undo"),#selector(SourceTextView.undo(_:)),"z"); item(edit,tr("Redo"),#selector(SourceTextView.redo(_:)),"z",[.command,.shift])
        edit.addItem(.separator()); item(edit,tr("Cut"),#selector(NSText.cut(_:)),"x"); item(edit,tr("Copy"),#selector(NSText.copy(_:)),"c")
        item(edit,tr("Paste"),#selector(NSText.paste(_:)),"v"); item(edit,tr("Select All"),#selector(NSText.selectAll(_:)),"a")
        edit.addItem(.separator())
        item(edit,tr("Find"),#selector(find(_:)),"f",.command,self).tag = NSTextFinder.Action.showFindInterface.rawValue
        item(edit,tr("Find Next"),#selector(find(_:)),"g",.command,self).tag = NSTextFinder.Action.nextMatch.rawValue
        let view = menu(tr("View"))
        item(view,tr("Explorer"),#selector(files),"e",[.command,.shift],self)
        item(view,tr("Find in Files"),#selector(search),"f",[.command,.shift],self)
        item(view,tr("Source Control"),#selector(git),"g",[.control,.shift],self)
        item(view,tr("Toggle Sidebar"),#selector(toggleSidebar),"b",.command,self)
        WordWrapSettings.shared.addMenuItem(to: view)
        EditorFontSettings.shared.addMenuItems(to: view)
        let go = menu(tr("Go")); item(go,tr("Back"),#selector(back),"-",.control,self); item(go,tr("Forward"),#selector(forward),"-",[.control,.shift],self)
        let window = menu(tr("Window")); item(window,tr("Minimize"),#selector(NSWindow.performMiniaturize(_:)),"m"); item(window,tr("Zoom"),#selector(NSWindow.performZoom(_:)))
        NSApp.windowsMenu = window; NSApp.mainMenu = main
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.setActivationPolicy(.regular)
app.delegate = delegate
app.run()
