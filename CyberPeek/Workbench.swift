import AppKit

private final class WorkbenchWindow: NSWindow {
    override func sendEvent(_ event: NSEvent) {
        // AppKit sends Option-only keystrokes to the text input system before the main menu.
        if event.type == .keyDown,
           event.modifierFlags.intersection([.command, .option, .control, .shift]) == .option,
           NSApp.mainMenu?.performKeyEquivalent(with: event) == true { return }
        super.sendEvent(event)
    }
}

final class Workbench: NSObject, NSWindowDelegate, NSSplitViewDelegate {
    static let defaultWindowSize = CGSize(width: 1180, height: 748)
    let window: NSWindow
    var windowLayout = WindowLayout()
    var applyingWindowLayout = false, layoutCaptureScheduled = false
    var verifyingStartupPlacement = false
    var exitingFullScreen = false, applyAfterFullScreenExit = false
    var frameBeforeFullScreen: String?
    var savedWindowFrame: String { frameBeforeFullScreen ?? window.frameDescriptor }
    let side = Sidebar(), quick = QuickOpen()
    let split = NSSplitView(), rail = NSView(), body = NSView(), editorHost = NSView()
    private var lastVisibleSidebarWidth: CGFloat = 260
    var sidebarWidth: CGFloat { side.view.isHidden ? lastVisibleSidebarWidth : side.view.frame.width }
    let tabs = NSStackView(), tabScroll = TabScrollView()
    let crumb = label("",11,color:Palette.muted), branch = label("",11), position = label("",11), format = label("",11)
    let statusMessage = label("",11,color:Palette.muted)
    let conflictBar = NSView(), crumbBar = NSView()
    let imagePreview = ImagePreview()
    let wordWrapSettings: WordWrapSettings
    lazy var wordWrapButton = ActionButton(icon: "arrow.turn.down.left", tipKey: "Word Wrap", size: 13) { [weak self] in
        self?.wordWrapSettings.toggle()
    }
    lazy var previewButton = ActionButton(icon: "eye", tip: tr("Preview SVG"), size: 13) { [weak self] in
        guard let self, let editor = self.current, editor.supportsSVGPreview else { return }
        editor.showsSVGPreview.toggle()
        self.show(editor)
    }
    private lazy var previousChange = ActionButton(icon: "arrow.up", tipKey: "Previous Git Change", size: 12) { [weak self] in
        self?.current?.navigateChange(forward: false)
    }
    private lazy var nextChange = ActionButton(icon: "arrow.down", tipKey: "Next Git Change", size: 12) { [weak self] in
        self?.current?.navigateChange(forward: true)
    }
    let pathPasteboard: NSPasteboard
    var projectButton: ActionButton!
    var activity: [Section:(ActionButton,NSView)] = [:]
    var root: URL?, documents = [DocumentTab](), activeDocument: DocumentTab?
    var onOpenFolder: ((URL) -> Void)?
    var onClose: ((Workbench) -> Void)?
    var onLeavingFullScreenForQuit: (() -> Void)?
    var current: Editor? { activeDocument as? Editor }
    var monitor: WorkspaceMonitor?, eventTask: DispatchWorkItem?
    private var gitJob: ShellJob?
    private var queuedGitPaths: Set<String>?
    private var fullGitRefreshQueued = false
    private var discoveryQueued = false
    private var backgroundGitPaths = [String]()
    private var focusRefresh: DispatchWorkItem?
    private var needsFullEventScan = false
    private var patchVersion = 0
    private var detailRefreshScheduled = false
    private var indexDirty = true
    private var pendingEventPaths = Set<String>()
    private let branchIcon = NSImageView(image: symbol("point.3.connected.trianglepath.dotted", size: 12) ?? NSImage())
    private struct LineComparison: Equatable {
        let document: ObjectIdentifier
        let revision: Int
        let repo: URL
        let head: String
        let path: String
    }
    private var lineComparison: LineComparison?
    private var lineJob: ShellJob?
    private var lineBaseline: GitLineBaseline?
    private let lineDiffQueue = DispatchQueue(label: "CyberPeek.gitLineDiff", qos: .utility)
    var queryJob: ShellJob?, indexJob: ShellJob?, queryVersion = 0, projectVersion = 0
    private var searchRefreshPending = false
    var pendingOpen: Target?
    var queuedFiles: ArraySlice<(url: URL, replacePreview: Bool)> = []
    var loadVersion = 0 { didSet { pendingOpen = nil } }
    var diskVersion = 0
    private var toolbarDelegate: ToolbarItems!
    var restoringSession: WorkspaceSession?
    enum Target: Codable, Hashable { case file(URL), patch(URL,Change), blob(URL,String,String) }
    struct Location { let target: Target; let line: Int; let column: Int }
    var targets: [String:Target] = [:], back = [Location](), forward = [Location]()
    var welcome: NSView!
    let moveToTrash: (URL) throws -> Void
    init(screen: NSScreen? = nil, pathPasteboard: NSPasteboard = .general, wordWrapSettings: WordWrapSettings = .shared, moveToTrash: @escaping (URL) throws -> Void = {
        try FileManager.default.trashItem(at: $0, resultingItemURL: nil)
    }) {
        let contentRect = NSRect(origin: .zero, size: Self.defaultWindowSize)
        window = WorkbenchWindow(contentRect: contentRect, styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                 backing: .buffered, defer: false, screen: screen)
        // The workspace session owns restoration, including which display to use.
        window.isRestorable = false
        self.pathPasteboard = pathPasteboard
        self.wordWrapSettings = wordWrapSettings
        self.moveToTrash = moveToTrash
        super.init()
        window.delegate = self; window.minSize = NSSize(width:740,height:420)
        window.tabbingMode = .disallowed
        window.title = "CyberPeek"; window.titleVisibility = .hidden; window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named:.darkAqua)
        window.backgroundColor = Palette.canvas; window.toolbarStyle = .unifiedCompact
        setupToolbar(); build()
        NotificationCenter.default.addObserver(self, selector: #selector(updateWordWrap), name: WordWrapSettings.didChange, object: wordWrapSettings)
        side.onFolder = { [weak self] in self?.chooseFolder() }
        side.onCopyRelativePath = { [weak self] url in self?.copyRelativePath(of: url) }
        side.onTrashFile = { [weak self] url in self?.trashFile(url) }
        side.onSearchFolder = { [weak self] folder in
            guard let self, let root = self.root else { return }
            let path = workspaceRelativePath(of: folder, from: root)
            self.selectSection(.search)
            self.side.searchBox.setDirectory(path == "." ? nil : path)
        }
        side.onRefresh = { [weak self] in self?.refresh() }
        side.onExpandDirectory = { [weak self] in self?.requestGitDetails() }
        side.onQuery = { [weak self] in self?.search($0) }
        side.onOpen = { [weak self] node,pin in self?.openNode(node,pin:pin) }
        side.onCommit = { [weak self] repo, commit in self?.loadCommit(commit, repo: repo) }
        quick.onChoose = { [weak self] path,line in
            guard let self, let root = self.root else { return }
            self.open(.file(root.appendingPathComponent(path)),line:line,pin:true)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(languageChanged), name: LanguageSettings.didChange, object: LanguageSettings.shared)
        selectSection(.files); show(nil)
        if screen == nil { window.center() }
    }
    @objc private func languageChanged() {
        if root == nil { projectButton.title = tr("  Open Folder") }
        for doc in documents {
            if let target = targets[doc.identity] { doc.title = DocumentRequest.title(for: target, url: doc.url) }
            if let editor = doc as? Editor, editor.showingEmptyDiff { editor.setPatch("") }
        }
        side.languageChanged()
        updatePreviewButton()
        statusMessage.stringValue = ""
        updateTabs()
        updateStatus()
    }

    private func setupToolbar() {
        projectButton = ProjectButton(icon:"magnifyingglass",tipKey: "Quick Open File  ⌘P",size:12) { [weak self] in self?.quickOpen() }
        projectButton.imagePosition = .imageLeading
        projectButton.title = tr("  Open Folder")
        projectButton.font = .systemFont(ofSize:12); projectButton.contentTintColor = Palette.text
        projectButton.wantsLayer = true; projectButton.layer?.cornerRadius = 6
        projectButton.layer?.backgroundColor = Palette.line.cgColor; projectButton.width(260); projectButton.height(25)
        let previous = ActionButton(icon:"arrow.left",tipKey: "Back  ⌃−") { [weak self] in self?.navigate(backwards:true) }
        let next = ActionButton(icon:"arrow.right",tipKey: "Forward  ⌃⇧−") { [weak self] in self?.navigate(backwards:false) }
        toolbarDelegate = ToolbarItems(views:["back":previous,"forward":next,"project":projectButton])
        let toolbar = NSToolbar(identifier:"WorkbenchToolbar"); toolbar.delegate = toolbarDelegate
        toolbar.displayMode = .iconOnly; toolbar.centeredItemIdentifier = .init("project")
        window.toolbar = toolbar
    }
    private func build() {
        let canvas = NSView(); window.contentView = canvas
        let footer = NSView(); footer.fill(Palette.chrome)
        branchIcon.contentTintColor = Palette.blue
        let info = stack([branchIcon,branch,statusMessage,NSView(),position,format],spacing:12)
        info.edgeInsets = .init(top:0,left:12,bottom:0,right:13); footer.place(info)
        let main = NSView()
        let vertical = stack([main,footer],vertical:true); canvas.place(vertical)
        for v in [main,footer] { v.widthAnchor.constraint(equalTo:vertical.widthAnchor).isActive = true }
        footer.height(24)
        rail.fill(Palette.rail)
        let railColumn = stack([],vertical:true)
        for (section,icon,tip) in [(Section.files,"doc.on.doc","Explorer  ⇧⌘E"),(.search,"magnifyingglass","Search  ⇧⌘F"),(.git,"arrow.triangle.branch","Source Control  ⌃⇧G")] {
            let button = ActionButton(icon:icon,tipKey:tip,size:21) { [weak self] in self?.selectSection(section) }
            let holder = NSView(), indicator = NSView(); holder.place(button)
            holder.width(49); holder.height(49); indicator.fill(Palette.blue)
            indicator.translatesAutoresizingMaskIntoConstraints = false; holder.addSubview(indicator)
            NSLayoutConstraint.activate([indicator.leadingAnchor.constraint(equalTo:holder.leadingAnchor),indicator.topAnchor.constraint(equalTo:holder.topAnchor,constant:8),
                indicator.bottomAnchor.constraint(equalTo:holder.bottomAnchor,constant:-8),indicator.widthAnchor.constraint(equalToConstant:2)])
            railColumn.addArrangedSubview(holder); activity[section] = (button,indicator)
        }
        railColumn.translatesAutoresizingMaskIntoConstraints = false; rail.addSubview(railColumn)
        NSLayoutConstraint.activate([railColumn.leadingAnchor.constraint(equalTo:rail.leadingAnchor),railColumn.topAnchor.constraint(equalTo:rail.topAnchor,constant:5)])
        split.isVertical = true; split.dividerStyle = .thin; split.delegate = self
        split.addArrangedSubview(side.view); split.addArrangedSubview(body)
        side.view.setFrameSize(NSSize(width:lastVisibleSidebarWidth,height:600))
        split.setHoldingPriority(.defaultHigh,forSubviewAt:0)
        let row = stack([rail,split]); main.place(row); rail.width(49)
        for v in [rail,split] { v.heightAnchor.constraint(equalTo:row.heightAnchor).isActive = true }
        body.fill(Palette.canvas); editorHost.fill(Palette.canvas)
        tabs.orientation = .horizontal; tabs.spacing = 1; tabs.alignment = .centerY
        tabScroll.documentView = tabs; tabScroll.drawsBackground = true; tabScroll.backgroundColor = Palette.sidebar
        tabScroll.hasHorizontalScroller = true
        tabScroll.height(35)
        let copyPath = ActionButton(icon: "doc.on.doc", tipKey: "Copy Relative Path", size: 12) { [weak self] in
            guard let self, let url = self.breadcrumbURL else { return }
            self.copyRelativePath(of: url)
        }
        copyPath.width(24); copyPath.height(24)
        let breadcrumb = stack([crumb, copyPath], spacing: 3)
        breadcrumb.translatesAutoresizingMaskIntoConstraints = false
        crumbBar.addSubview(breadcrumb)
        wordWrapButton.setButtonType(.pushOnPushOff)
        let buttons = [previewButton, wordWrapButton, previousChange, nextChange]
        let changeButtons = stack(buttons, spacing: 2)
        for button in buttons { button.width(24); button.height(24) }
        changeButtons.translatesAutoresizingMaskIntoConstraints = false
        crumbBar.addSubview(changeButtons)
        NSLayoutConstraint.activate([
            breadcrumb.leadingAnchor.constraint(equalTo: crumbBar.leadingAnchor, constant: 6),
            breadcrumb.trailingAnchor.constraint(lessThanOrEqualTo: changeButtons.leadingAnchor, constant: -6),
            changeButtons.trailingAnchor.constraint(equalTo: crumbBar.trailingAnchor, constant: -6),
            changeButtons.centerYAnchor.constraint(equalTo: crumbBar.centerYAnchor),
            breadcrumb.centerYAnchor.constraint(equalTo: crumbBar.centerYAnchor)
        ])
        crumbBar.height(28); crumbBar.fill(Palette.canvas)
        let compare = ActionButton("Compare Versions",tipKey: "Compare the disk version with your edits") { [weak self] in self?.compareConflict() }
        compare.contentTintColor = Palette.blue
        let conflictRow = stack([localizedLabel("The file changed on disk. Your edits are preserved.", 12),compare,NSView()],spacing:10)
        conflictBar.place(conflictRow,inset:6); conflictBar.fill(Palette.rgb(0x41382b)); conflictBar.height(32)
        let area = stack([tabScroll,crumbBar,conflictBar,editorHost],vertical:true)
        body.place(area)
        for v in [tabScroll,crumbBar,conflictBar,editorHost] { v.widthAnchor.constraint(equalTo:area.widthAnchor).isActive = true }
        welcome = welcomeView()
        setSidebarWidth(lastVisibleSidebarWidth)
    }
    private func welcomeView() -> NSView {
        let container = NSView()
        let title = label("CyberPeek",33,color:Palette.text,weight:.medium)
        let open = ActionButton("  Open Folder…",icon:"folder",tipKey: "Open Folder  ⇧⌘O") { [weak self] in self?.chooseFolder() }
        open.contentTintColor = Palette.blue
        let jump = ActionButton("  Quick Open File",icon:"magnifyingglass",tipKey: "Quick Open  ⌘P") { [weak self] in self?.quickOpen() }
        let search = ActionButton("  Search in Project",icon:"text.magnifyingglass",tipKey: "Search  ⇧⌘F") { [weak self] in self?.selectSection(.search) }
        let lines = stack([title,stack([open,label("⇧⌘O",11,color:Palette.muted)],spacing:18),
                           stack([jump,label("⌘P",11,color:Palette.muted)],spacing:18),
                           stack([search,label("⇧⌘F",11,color:Palette.muted)],spacing:18)],vertical:true,spacing:16)
        container.addSubview(lines); lines.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([lines.centerXAnchor.constraint(equalTo:container.centerXAnchor),lines.centerYAnchor.constraint(equalTo:container.centerYAnchor,constant:-18)])
        return container
    }
    func selectSection(_ section: Section) {
        if side.view.isHidden { toggleSidebar() }
        for (key,pair) in activity {
            pair.0.contentTintColor = key == section ? Palette.text : Palette.muted; pair.1.isHidden = key != section
        }
        side.switchTo(section)
        if let activeDocument { side.reveal(activeDocument.url) }
        if section == .search { window.makeFirstResponder(side.query) }
        if section == .git {
            if side.git == nil { refreshGit() } else { scheduleFocusGitRefresh() }
        }
    }
    func setSidebarWidth(_ width: CGFloat) {
        guard width.isFinite, width > 0 else { return }
        lastVisibleSidebarWidth = width
        guard !side.view.isHidden else { return }
        window.contentView?.layoutSubtreeIfNeeded()
        split.setPosition(width, ofDividerAt: 0)
    }

    func toggleSidebar() {
        lastVisibleSidebarWidth = sidebarWidth
        side.view.isHidden.toggle()
        split.adjustSubviews()
        if !side.view.isHidden { setSidebarWidth(lastVisibleSidebarWidth) }
    }
    func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat { 170 }
    func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat { splitView.bounds.width-300 }
    func chooseFolder() {
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.prompt = tr("Open")
        panel.beginSheetModal(for:window) { [weak self] result in
            guard result == .OK, let self, let url = panel.url else { return }
            if let onOpenFolder = self.onOpenFolder { onOpenFolder(url) }
            else { self.openFolder(url) }
        }
    }
    func quickOpen() {
        guard root != nil else { chooseFolder(); return }
        quick.show(in: window)
        indexIfNeeded()
    }
    func cancelWorkspaceJobs() {
        projectVersion += 1; loadVersion += 1; queryVersion += 1; diskVersion += 1
        queuedFiles = []
        restoringSession = nil
        monitor = nil
        queryJob?.cancel(); indexJob?.cancel(); gitJob?.cancel(); eventTask?.cancel(); lineJob?.cancel()
        searchRefreshPending = false
        gitJob = nil
        indexJob = nil
        indexDirty = true
        quick.isLoading = false
        queuedGitPaths = nil
        fullGitRefreshQueued = false
        discoveryQueued = false
        backgroundGitPaths.removeAll()
        focusRefresh?.cancel()
        focusRefresh = nil
        needsFullEventScan = false
        eventTask = nil
        patchVersion += 1
        pendingEventPaths.removeAll()
        lineJob = nil
        lineComparison = nil
        lineBaseline = nil
    }
    func openFolder(_ url: URL, remember: Bool = true) {
        let folder = url.resolvingSymlinksInPath().standardizedFileURL
        guard folder.isFileURL, (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return }
        guard documents.allSatisfy({ confirmClosing($0) }) else { return }
        cancelWorkspaceJobs()
        if quick.isVisible { quick.dismiss() }
        root = folder; quick.folder = folder; documents = []; targets = [:]; back = []; forward = []; quick.paths = []
        side.reset(folder); selectSection(.files); show(nil)
        window.title = "\(url.lastPathComponent) — CyberPeek"; projectButton.title = "  \(url.lastPathComponent)"
        if remember { UserDefaults.standard.set(folder.path,forKey:"lastFolder") }
        monitor = WorkspaceMonitor(url:folder) { [weak self] paths in self?.scheduleRefresh(paths) }
        refresh()
    }
    private func scheduleRefresh(_ paths: [String]) {
        guard root != nil else { return }
        if paths.isEmpty { needsFullEventScan = true }
        pendingEventPaths.formUnion(paths)
        guard eventTask == nil else { return }
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.eventTask = nil
            let changed = self.needsFullEventScan ? nil : self.pendingEventPaths
            self.needsFullEventScan = false
            self.pendingEventPaths.removeAll()
            self.refresh(changedPaths: changed)
        }
        eventTask = item
        DispatchQueue.main.asyncAfter(deadline:.now()+0.22,execute:item)
    }
    func refresh(changedPaths: Set<String>? = nil) {
        indexDirty = true
        indexIfNeeded()
        if let changedPaths { refreshGit(changedPaths: changedPaths) } else { reconcileGit() }
        if let root, !side.query.stringValue.isEmpty,
           changedPaths?.contains(where: { WorkspaceSearch.mayAffectResults($0, in: root) }) != false {
            if queryJob != nil { searchRefreshPending = true }
            else { search(side.query.stringValue, keepingResults: true) }
        }
        checkDisk()
    }
    private func indexIfNeeded() {
        guard let root, quick.isVisible, indexDirty, indexJob == nil else { return }
        let version = projectVersion
        indexDirty = false
        quick.isLoading = true
        let job = ShellJob(); indexJob = job
        DispatchQueue.global(qos:.utility).async {
            let paths = try? WorkspaceSearch.paths(in:root,job:job)
            DispatchQueue.main.async {
                guard self.projectVersion == version, self.indexJob === job else { return }
                self.indexJob = nil
                self.quick.isLoading = false
                self.quick.paths = paths ?? []
                self.indexIfNeeded()
            }
        }
    }
    private var gitDetailDirectories: Set<String> {
        var directories = side.expandedDirectoryPaths
        if let doc = current, doc.base != nil { directories.insert(doc.url.deletingLastPathComponent().path) }
        return directories
    }
    private func requestGitDetails() {
        guard !detailRefreshScheduled, gitJob == nil else { return }
        detailRefreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.detailRefreshScheduled = false
            guard self.gitJob == nil, let tree = self.side.git?.fileTree,
                  self.gitDetailDirectories.contains(where: { tree.untrackedChildren[$0] == nil && tree.coversUntrackedDirectory($0) }) else { return }
            self.refreshGit(changedPaths: [])
        }
    }
    func refreshGit(changedPaths: Set<String>? = nil) {
        refreshCurrentPatch()
        if let changedPaths {
            if queuedGitPaths == nil { queuedGitPaths = [] }
            queuedGitPaths?.formUnion(changedPaths)
        } else { fullGitRefreshQueued = true }
        runNextGitRefresh()
    }

    func scheduleFocusGitRefresh() {
        guard side.git != nil else { return }
        focusRefresh?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.focusRefresh = nil
            self.checkDisk()
            self.reconcileGit()
        }
        focusRefresh = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: item)
    }

    private func reconcileGit() {
        guard let state = side.git else { refreshGit(); return }
        let visible = activeDocument.flatMap { state.repository(containing: $0.url.path) }
        var seen = Set(backgroundGitPaths.compactMap { state.repository(containing: $0)?.commonDirectory })
        if let visible { seen.insert(visible.commonDirectory) }
        for repo in state.repositories where seen.insert(repo.commonDirectory).inserted {
            backgroundGitPaths.append(repo.repo.path)
        }
        discoveryQueued = true
        refreshGit(changedPaths: visible.map { [$0.repo.path] } ?? [])
    }

    private func runNextGitRefresh() {
        guard gitJob == nil, let root else { return }
        let changedPaths: Set<String>?
        let discover: Bool
        let background: Bool
        if fullGitRefreshQueued {
            changedPaths = nil
            discover = true
            background = false
            queuedGitPaths = nil
            fullGitRefreshQueued = false
            discoveryQueued = false
            backgroundGitPaths.removeAll()
        } else if let paths = queuedGitPaths {
            changedPaths = paths
            discover = side.git == nil
            background = false
            queuedGitPaths = nil
        } else if discoveryQueued {
            changedPaths = []
            discover = true
            background = true
            discoveryQueued = false
        } else if !backgroundGitPaths.isEmpty {
            let batch = backgroundGitPaths.prefix(2)
            changedPaths = Set(batch)
            discover = false
            background = true
            backgroundGitPaths.removeFirst(batch.count)
        } else {
            if side.section != .search, side.git?.fileTree.untrackedRoots.isEmpty == false { requestGitDetails() }
            return
        }
        let previous = side.git
        let directories = gitDetailDirectories
        let job = ShellJob(); gitJob = job
        let version = projectVersion
        DispatchQueue.global(qos:.utility).async {
            let needsDiscovery = !discover && !background && changedPaths.map { previous?.needsDiscovery(for: $0) ?? false } == true
            let result = Result { try WorkspaceGit.read(in: root, previous: previous, changedPaths: changedPaths,
                                                       directories: directories, rediscover: discover, job: job) }
            let unchanged = background && (try? result.get()) == previous
            DispatchQueue.main.async {
                guard self.projectVersion == version, self.gitJob === job else { return }
                self.gitJob = nil
                switch result {
                case let .success(state):
                    self.side.git = state
                case let .failure(error):
                    self.side.git = nil
                    self.side.gitMessage = error.localizedDescription
                }
                if needsDiscovery { self.discoveryQueued = true }
                if !unchanged {
                    self.updateBranch()
                    if self.side.section != .search { self.side.reload() }
                    self.refreshLineChanges()
                }
                self.runNextGitRefresh()
            }
        }
    }
    private func refreshCurrentPatch() {
        patchVersion += 1
        let pass = patchVersion
        if let doc = current, case let .patch(repo, change)? = targets[doc.identity], change.revision == nil {
            DispatchQueue.global(qos:.utility).async {
                let patch = try? GitState(repo:repo).diff(change)
                DispatchQueue.main.async {
                    if self.patchVersion == pass, self.current === doc, let patch { doc.setPatch(patch) }
                }
            }
        }
    }
    func updateBranch() {
        let repository: GitState?
        switch activeDocument.flatMap({ targets[$0.identity] }) {
        case let .patch(repo, _), let .blob(repo, _, _):
            repository = side.git?.repositories.first { $0.repo.path == repo.path }
        default:
            // With no tab, only show a branch if the workspace itself belongs to a repo.
            repository = (activeDocument?.url ?? root).flatMap { side.git?.repository(containing: $0.path) }
        }
        branch.stringValue = repository?.branch ?? ""
        branch.toolTip = repository?.repo.path
        branch.isHidden = repository == nil
        branchIcon.isHidden = repository == nil
    }
    func refreshLineChanges() {
        defer { updateChangeButtons() }
        var immediate = GitLineChanges()
        if let doc = current, !doc.showsSVGPreview, doc.base != nil, let workspace = side.git, let git = workspace.repository(containing: doc.url.path), let root,
           doc.url.pathComponents.starts(with: root.pathComponents) {
            let changes = workspace.fileTree.changes[doc.url.path] ?? []
            let parent = doc.url.deletingLastPathComponent().path
            if changes.isEmpty, workspace.fileTree.untrackedChildren[parent] == nil, workspace.fileTree.coversUntrackedDirectory(parent) {
                requestGitDetails()
            }
            let staged = changes.first { $0.area == .staged }
            let working = changes.first { $0.area == .working }
            let addedInIndex = staged?.flag == "A" && working?.flag != "A" && working?.flag != "U"
            let addedInWorktree = staged == nil && (working?.flag == "A" || changes.first?.area == .untracked)
            if addedInIndex || addedInWorktree || staged?.flag == "C" {
                immediate = .added(lines: doc.contentLineCount)
            } else if let head = git.head, doc.dirty || !changes.isEmpty {
                let oldPath = changes.first { $0.flag == "R" }?.oldPath
                let path = oldPath ?? workspaceRelativePath(of: doc.url, from: git.repo)
                compareLines(in: doc, repo: git.repo, head: head, path: path)
                return
            }
        }
        lineJob?.cancel()
        lineJob = nil
        lineComparison = nil
        lineBaseline = nil
        current?.setLineChanges(immediate)
    }
    @objc func updateWordWrap() {
        let enabled = wordWrapSettings.isEnabled
        wordWrapButton.state = enabled ? .on : .off
        wordWrapButton.contentTintColor = enabled ? Palette.blue : Palette.muted
        wordWrapButton.isHidden = current == nil || current?.showsSVGPreview == true
        if !wordWrapButton.isHidden { current?.setWordWrap(enabled) }
    }

    private func updateChangeButtons() {
        let enabled = current?.lineChanges.hunks.isEmpty == false
        previousChange.isEnabled = enabled
        nextChange.isEnabled = enabled
    }
    private func compareLines(in doc: Editor, repo: URL, head: String, path: String) {
        let request = LineComparison(document: ObjectIdentifier(doc), revision: doc.revision, repo: repo, head: head, path: path)
        guard request != lineComparison else { return }
        lineJob?.cancel()
        lineComparison = request
        let baseline: GitLineBaseline
        if let cached = lineBaseline, cached.repo == repo, cached.revision == head, cached.path == path { baseline = cached }
        else { baseline = GitLineBaseline(repo: repo, revision: head, path: path); lineBaseline = baseline }
        let job = ShellJob()
        lineJob = job
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self, weak doc] in
            guard let self, let doc, self.lineJob === job else { return }
            let snapshot = doc.text.string
            self.lineDiffQueue.async {
                let result = try? baseline.compare(snapshot, job: job)
                DispatchQueue.main.async {
                    guard self.lineJob === job, self.current === doc else { return }
                    self.lineJob = nil
                    if result == nil { self.lineComparison = nil }
                    doc.setLineChanges(result ?? GitLineChanges())
                    self.updateChangeButtons()
                }
            }
        }
    }
    func search(_ query: String, keepingResults: Bool = false) {
        queryJob?.cancel(); queryJob = nil; queryVersion += 1
        searchRefreshPending = false
        let version = queryVersion
        if !keepingResults {
            side.hits = []; side.searchStatus = query.isEmpty ? .idle : .searching
            if side.section == .search { side.reload() }
        }
        guard !query.isEmpty, let root else { return }
        let options = side.searchBox.options
        let job = ShellJob(); queryJob = job
        DispatchQueue.global(qos:.userInitiated).asyncAfter(deadline:.now()+0.14) {
            var errorText: String?
            var refreshed: [SearchHit] = []
            do {
                try WorkspaceSearch.find(query, in: root, options: options, job: job) { hits in
                    if keepingResults { refreshed += hits; return }
                    DispatchQueue.main.async {
                        guard self.queryVersion == version else { return }
                        self.side.hits += hits
                        if self.side.section == .search { self.side.reload() }
                    }
                }
            } catch is CancellationError {} catch { errorText = error.localizedDescription }
            let problem = errorText
            let replacement = keepingResults && problem == nil ? refreshed : nil
            DispatchQueue.main.async {
                guard self.queryVersion == version else { return }
                self.queryJob = nil
                if let replacement, self.side.hits != replacement {
                    self.side.hits = replacement
                    if self.side.section == .search { self.side.reload() }
                }
                let n = self.side.hits.count
                self.side.searchStatus = problem.map(SearchStatus.error) ?? .matches(n)
                if self.searchRefreshPending { self.search(query, keepingResults: true) }
            }
        }
    }
    private func loadCommit(_ commit: Commit, repo: URL) {
        guard let git = side.git?.repositories.first(where: { $0.repo == repo }) else { return }
        let v = projectVersion
        DispatchQueue.global().async {
            let changes = Result { try git.commitFiles(commit.id) }
            DispatchQueue.main.async {
                guard self.projectVersion == v else { return }
                switch changes {
                case let .success(items): self.side.loadedCommit(commit.id, repo: repo, changes: items)
                case let .failure(err): self.statusMessage.stringValue = err.localizedDescription
                }
            }
        }
    }
    private func openNode(_ node: SideNode, pin: Bool) {
        switch node.role {
        case let .file(url, deletion):
            let target: Target
            if let deletion, let git = side.git?.repository(containing: url.path) { target = .patch(git.repo, deletion) }
            else { target = .file(url) }
            open(target, pin: pin, explorerReveal: .preserve)
        case let .hit(hit):
            if let root {
                open(.file(root.appendingPathComponent(hit.path)), line: hit.line, column: hit.column, matchLength: hit.length, pin: pin)
            }
        case let .change(repo, c):
            open(.patch(repo, c), pin: pin)
        default: break
        }
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool { documents.allSatisfy { confirmClosing($0) } }
    func windowDidBecomeMain(_ notification: Notification) {
        scheduleFocusGitRefresh()
    }
    func windowWillClose(_ notification: Notification) {
        if quick.isVisible { quick.dismiss() }
        completeFullScreenExitForQuit()
        onClose?(self)
        cancelWorkspaceJobs()
        root = nil
    }
}

private final class ProjectButton: ActionButton {
    override class var cellClass: AnyClass? {
        get { ProjectButtonCell.self }
        set { }
    }
}

private final class ProjectButtonCell: NSButtonCell {
    override func drawInterior(withFrame frame: NSRect, in view: NSView) {
        super.drawInterior(withFrame: frame.insetBy(dx: 5, dy: 0), in: view)
    }
}

private final class ToolbarItems: NSObject, NSToolbarDelegate {
    let views: [String:NSView]
    init(views:[String:NSView]) { self.views = views }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { toolbarDefaultItemIdentifiers(toolbar) }
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.init("back"),.init("forward"),.flexibleSpace,.init("project"),.flexibleSpace]
    }
    func toolbar(_ toolbar: NSToolbar,itemForItemIdentifier id: NSToolbarItem.Identifier,willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        guard let view = views[id.rawValue] else { return nil }
        let item = NSToolbarItem(itemIdentifier:id)
        item.view = view
        if let key = (view as? ActionButton)?.localizedTipKey {
            localize(item) { $0.label = tr(key) }
        } else { item.label = id.rawValue }
        return item
    }
}
