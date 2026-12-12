import AppKit

enum Section: String { case files = "Explorer", search = "Search", git = "Source Control" }

enum SearchStatus {
    case idle, searching, matches(Int), error(String)

    var title: String {
        switch self {
        case .idle: return ""
        case .searching: return tr("Searching…")
        case .matches(1200): return tr("Showing the first 1200 matches")
        case .matches(1): return tr("1 match")
        case let .matches(count): return tr("%ld matches", count)
        case let .error(message): return message
        }
    }
}

final class SideNode {
    enum Role {
        case directory(URL), file(URL, deletion: Change? = nil), group, repository(String), hit(SearchHit), change(URL, Change), commit(URL, Commit), message
        case untrackedDirectory(URL, URL), changeRange(URL, [Change], Range<Int>, Bool)
    }
    let key: String
    fileprivate(set) var name: String
    fileprivate(set) var role: Role
    var children: [SideNode]?
    init(_ name: String, _ key: String, _ role: Role, children: [SideNode]? = nil) {
        self.name = name; self.key = key; self.role = role; self.children = children
    }
    static func searchHit(_ hit: SearchHit) -> SideNode {
        SideNode("\(hit.line)   \(hit.excerpt)", "\(hit.path):\(hit.line):\(hit.column)", .hit(hit))
    }

    var expandable: Bool {
        switch role { case .directory,.untrackedDirectory,.changeRange,.group,.repository,.commit: return true; default: return false }
    }
    fileprivate var gitDetail: String? {
        switch role {
        case let .repository(branch): return branch
        case let .change(_, change): return change.flag
        default: return nil
        }
    }
    func items(in tree: GitFileTree?) -> [SideNode] {
        if let children { return children }
        switch role {
        case let .untrackedDirectory(repo, url):
            if let changes = tree?.untrackedChildren[url.path] {
                children = Self.changeNodes(changes, repo: repo, shortNames: true, parentKey: key)
            } else {
                children = [SideNode(tr("Loading…"), key + "|loading", .message)]
            }
            return children ?? []
        case let .changeRange(repo, changes, range, shortNames):
            children = Self.changeNodes(changes, repo: repo, range: range, shortNames: shortNames, parentKey: key)
            return children ?? []
        default: break
        }
        guard case let .directory(url) = role else { return [] }
        let nodes = Self.directoryItems(at: url, tree: tree)
        children = nodes
        return nodes
    }
    fileprivate static func directoryItems(at url: URL, tree: GitFileTree?) -> [SideNode] {
        let keys: Set<URLResourceKey> = [.isDirectoryKey,.isSymbolicLinkKey]
        let urls = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: Array(keys))) ?? []
        let hidden: Set<String> = [".git",".DS_Store",".vendor",".build","DerivedData"]
        var nodes: [SideNode] = urls.compactMap { child in
            guard !hidden.contains(child.lastPathComponent) else { return nil }
            let values = try? child.resourceValues(forKeys: keys)
            let folder = values?.isDirectory == true && values?.isSymbolicLink != true
            let item = url.appendingPathComponent(child.lastPathComponent, isDirectory: folder)
            return SideNode(item.lastPathComponent, item.path, folder ? .directory(item) : .file(item))
        }
        if let tree, let deleted = tree.deletedChildren[url.path] {
            let missing = deleted.subtracting(nodes.map(\.name)).subtracting(hidden)
            for name in missing {
                let child = url.appendingPathComponent(name, isDirectory: false)
                if let deletion = tree.changes[child.path]?.last(where: { $0.flag == "D" }) {
                    nodes.append(SideNode(name,child.path,.file(child, deletion: deletion)))
                } else {
                    nodes.append(SideNode(name,child.path,.directory(child)))
                }
            }
        }
        nodes.sort { $0.expandable == $1.expandable ? $0.name.localizedStandardCompare($1.name) == .orderedAscending : $0.expandable }
        return nodes
    }

    fileprivate static func changeListKey(_ change: Change, repo: URL) -> String {
        "\(repo.path)|\(change.area.rawValue)|\(change.revision ?? "")"
    }

    static func changeNodes(_ changes: [Change], repo: URL, range: Range<Int>? = nil,
                            shortNames: Bool = false, parentKey: String? = nil) -> [SideNode] {
        let range = range ?? changes.indices
        // Keep even a flat directory with thousands of siblings out of a single outline expansion.
        let limit = 200
        if range.count > limit {
            var size = limit
            while (range.count - 1) / size >= limit { size *= limit }
            return stride(from: range.lowerBound, to: range.upperBound, by: size).map { start in
                let end = min(start + size, range.upperBound)
                let first = changes[start], last = changes[end-1]
                let title = "\((first.path as NSString).lastPathComponent) … \((last.path as NSString).lastPathComponent)"
                let parent = parentKey ?? changeListKey(first, repo: repo)
                return SideNode(title, "\(parent)|range|\(start)|\(size)",
                                .changeRange(repo, changes, start..<end, shortNames))
            }
        }
        return changes[range].map { change in
            let name = shortNames ? (change.path as NSString).lastPathComponent : change.path
            let key = changeListKey(change, repo: repo) + "|" + change.path
            if change.isUntrackedDirectory {
                return SideNode(name, key, .untrackedDirectory(repo, repo.appendingPathComponent(change.path, isDirectory: true)))
            }
            return SideNode(name, key, .change(repo, change))
        }
    }
}

private extension NSClipView {
    // Adjust the viewport during layout without showing AppKit's user-scroll indicator.
    func restoreOrigin(_ origin: NSPoint) {
        var target = bounds
        target.origin = origin
        let constrained = constrainBoundsRect(target).origin
        if constrained != bounds.origin { setBoundsOrigin(constrained) }
    }
}

private final class FileOutline: NSOutlineView {
    var onSearchFolder: ((URL) -> Void)?
    var activateSelection: (() -> Void)?
    var onCopyRelativePath: ((URL) -> Void)?
    var onTrashFile: ((URL) -> Void)?
    var preservingViewport = false

    override func setFrameSize(_ newSize: NSSize) {
        if preservingViewport, newSize.height < frame.height, let clip = enclosingScrollView?.contentView {
            // Clamp before AppKit scrolls a viewport that extended past the new last row.
            let lastOrigin = frame.minY + newSize.height - clip.bounds.height
            if clip.bounds.minY > lastOrigin {
                clip.restoreOrigin(NSPoint(x: clip.bounds.minX, y: lastOrigin))
            }
        }
        super.setFrameSize(newSize)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let row = row(at: convert(event.locationInWindow, from: nil))
        guard row >= 0, let node = item(atRow: row) as? SideNode else { return nil }
        let url: URL
        switch node.role {
        case let .file(file, _), let .directory(file): url = file
        default: return nil
        }
        let menu = NSMenu()
        let item = menu.addItem(withTitle: tr("Copy Relative Path"), action: #selector(copyPath(_:)), keyEquivalent: "")
        item.target = self
        item.image = symbol("doc.on.doc", size: 13)
        item.representedObject = url
        // Git also supplies rows for files and directories that no longer exist on disk.
        if (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil {
            if case .directory = node.role {
                let find = menu.addItem(withTitle: tr("Find in This Folder"), action: #selector(searchFolder(_:)), keyEquivalent: "")
                find.target = self
                find.image = symbol("magnifyingglass", size: 13)
                find.representedObject = url
            }
            let reveal = menu.addItem(withTitle: tr("Reveal in Finder"), action: #selector(revealInFinder(_:)), keyEquivalent: "")
            reveal.target = self
            reveal.image = symbol("magnifyingglass", size: 13)
            reveal.representedObject = url
        }
        if case .file(_, deletion: nil) = node.role {
            menu.addItem(.separator())
            let trash = menu.addItem(withTitle: tr("Move to Trash"), action: #selector(trashFile(_:)), keyEquivalent: "")
            trash.target = self
            trash.image = symbol("trash", size: 13)
            trash.representedObject = url
        }
        return menu
    }

    @objc private func searchFolder(_ sender: NSMenuItem) {
        if let url = sender.representedObject as? URL { onSearchFolder?(url) }
    }
    @objc private func copyPath(_ sender: NSMenuItem) {
        if let url = sender.representedObject as? URL { onCopyRelativePath?(url) }
    }
    @objc private func revealInFinder(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
    @objc private func trashFile(_ sender: NSMenuItem) {
        if let url = sender.representedObject as? URL { onTrashFile?(url) }
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 76 { activateSelection?() }
        else { super.keyDown(with:event) }
    }
}

private struct FileBadge: Equatable {
    let text: String
    let fontSize: CGFloat
    let color: NSColor
    let toolTip: String

    init?(_ node: SideNode, in tree: GitFileTree?) {
        guard let tree else { return nil }
        if let changes = tree.changes[node.key], let last = changes.last {
            text = changes.map(\.flag).joined()
            fontSize = 10
            toolTip = ([node.name] + changes.map { "\($0.area.title) \($0.flag)" }).joined(separator: " · ")
            switch last.flag {
            case "A": color = Palette.green
            case "U": color = last.area == .untracked ? Palette.green : Palette.red
            case "D": color = Palette.red
            default: color = Palette.blue
            }
        } else {
            guard tree.changedDirectories.contains(node.key) else { return nil }
            text = "•"
            fontSize = 19 // The system font's bullet is 4 points across at this size.
            color = Palette.blue
            toolTip = tr("%@ · Contains Git changes", node.name)
        }
    }
}

final class Sidebar: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate {
    let view = NSView(), searchBox = SearchControls()
    var query: NSSearchField { searchBox.query }
    var onSearchFolder: ((URL) -> Void)? {
        didSet { outline.onSearchFolder = onSearchFolder }
    }
    private let outline = FileOutline()
    let header = label(tr("Explorer"), 12, weight: .semibold), count = label("",10,color: Palette.muted)
    var onOpen: ((SideNode, Bool) -> Void)?
    var onCopyRelativePath: ((URL) -> Void)? {
        didSet { outline.onCopyRelativePath = onCopyRelativePath }
    }
    var onTrashFile: ((URL) -> Void)? {
        didSet { outline.onTrashFile = onTrashFile }
    }
    var onQuery: ((String) -> Void)?
    var onCommit: ((URL, Commit) -> Void)?
    var onFolder: (() -> Void)?
    var onRefresh: (() -> Void)?
    var onExpandDirectory: (() -> Void)?
    private(set) var section = Section.files
    var folder: URL?
    var git: WorkspaceGit?
    var gitMessage: String?
    var hits: [SearchHit] = []
    var searchInfo: String { searchStatus.title }
    var searchStatus = SearchStatus.idle {
        didSet { if section == .search { updateSearchInfo() } }
    }
    private func updateSearchInfo() {
        count.stringValue = searchInfo.components(separatedBy: .newlines).last ?? searchInfo
        count.toolTip = searchInfo
    }
    private var roots: [SideNode] = []
    private var displayedFileTree: GitFileTree?
    private var states: [Section: Set<String>] = [:]
    private var gitExpansion = [String: Bool]()
    private var reloading = false
    private var commitCache: [String:[SideNode]] = [:]
    private let controls = NSView()
    private lazy var collapseButton = ActionButton(icon: "rectangle.stack.badge.minus", tipKey: "Collapse All Folders") { [weak self] in
        self?.collapseFolders()
    }
    override init() {
        super.init()
        view.fill(Palette.sidebar)
        let refresh = ActionButton(icon: "arrow.clockwise", tipKey: "Refresh") { [weak self] in self?.onRefresh?() }
        let folderButton = ActionButton(icon: "folder.badge.plus", tipKey: "Open Folder…") { [weak self] in self?.onFolder?() }
        collapseButton.isHidden = true
        let heading = stack([header, NSView(), folderButton, refresh, collapseButton], spacing: 9)
        controls.place(heading, inset: 9)
        searchBox.onChange = { [weak self] in
            guard let self else { return }
            self.onQuery?(self.query.stringValue)
        }
        outline.activateSelection = { [weak self] in self?.activate(pin:true, keyboard:true) }
        configureTable(outline); outline.outlineTableColumn = outline.tableColumns.first
        outline.autoresizesOutlineColumn = false
        outline.autoresizingMask = [.width]
        outline.indentationPerLevel = 11
        outline.dataSource = self; outline.delegate = self
        outline.target = self; outline.action = #selector(click); outline.doubleAction = #selector(doubleClick)
        let scroller = resultScroll(outline)
        let foot = NSView()
        foot.place(count,inset: 6)
        let column = stack([controls,searchBox,scroller,foot], vertical: true)
        view.place(column); controls.height(39); foot.height(26)
        for child in [controls,searchBox,scroller,foot] { child.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true }
        searchBox.isHidden = true
    }
    func languageChanged() {
        header.stringValue = tr(section.rawValue)
        switch section {
        case .files:
            let rows = outline.rows(in: outline.visibleRect)
            if rows.length > 0 { outline.reloadData(forRowIndexes: IndexSet(integersIn: rows.location..<NSMaxRange(rows)), columnIndexes: [0]) }
        case .search: updateSearchInfo()
        case .git: reload()
        }
    }
    func reset(_ url: URL) {
        folder = url; git = nil; gitMessage = nil; searchBox.reset(); hits = []; searchStatus = .idle
        states = [:]; gitExpansion = [:]; roots = []; commitCache = [:]
        switchTo(.files)
    }
    func switchTo(_ next: Section) {
        if section == .git && next == .git { return }
        remember()
        outline.indentationMarkerFollowsCell = next == .files
        section = next; roots = []; header.stringValue = tr(section.rawValue)
        count.toolTip = nil
        searchBox.isHidden = section != .search
        collapseButton.isHidden = section != .files || folder == nil
        reload(rememberCurrent: false)
    }
    private func collapseFolders() {
        guard section == .files, let root = roots.first else { return }
        states[.files] = outline.isItemExpanded(root) ? [root.key] : []
        reload(rememberCurrent: false)
    }
    private func remember() {
        guard !roots.isEmpty else { return }
        if section == .git {
            for row in 0..<outline.numberOfRows {
                if let node = outline.item(atRow: row) as? SideNode, node.expandable {
                    gitExpansion[node.key] = outline.isItemExpanded(node)
                }
            }
            return
        }
        states[section] = Set((0..<outline.numberOfRows).compactMap { row in
            guard let node = outline.item(atRow: row) as? SideNode, outline.isItemExpanded(node) else { return nil }
            return node.key
        })
    }
    private func visibleRowOffsets(in rect: NSRect) -> [String: CGFloat] {
        var offsets = [String: CGFloat]()
        for row in Range(outline.rows(in: rect)) ?? 0..<0 {
            if let node = outline.item(atRow: row) as? SideNode {
                offsets[node.key] = outline.rect(ofRow: row).minY - rect.minY
            }
        }
        return offsets
    }
    func reload(rememberCurrent: Bool = true) {
        let previous = displayedFileTree
        displayedFileTree = section == .files ? git?.fileTree : nil
        if rememberCurrent {
            switch section {
            case .files: refreshFiles(previous: previous)
            case .search: refreshSearchResults()
            case .git:
                remember()
                refreshGitRows(gitRoots())
            }
            return
        }
        let selected = outline.selectedRow >= 0 ? (outline.item(atRow: outline.selectedRow) as? SideNode)?.key : nil
        reloading = true
        switch section {
        case .files:
            roots = folder.map { [SideNode($0.lastPathComponent,$0.path,.directory($0))] } ?? []
            count.stringValue = ""
        case .git:
            roots = gitRoots()
        case .search:
            let groups = Dictionary(grouping: hits, by: \.path)
            roots = groups.keys.sorted().map { path in
                SideNode(path,path,.group,children: groups[path]!.map(SideNode.searchHit))
            }
            updateSearchInfo()
        }
        outline.reloadData()
        func expand(_ nodes: [SideNode], depth: Int) {
            for node in nodes where node.expandable {
                let open = states[section]?.contains(node.key) ?? (depth == 0)
                if open || (section == .search && depth == 0 && groupsNew.contains(node.key)) {
                    outline.expandItem(node); expand(node.items(in: git?.fileTree),depth:depth+1)
                }
            }
        }
        let groupsNew = Set(roots.map(\.key)).subtracting(previousSearchGroups)
        if section == .search { previousSearchGroups = Set(roots.map(\.key)) }
        if section == .git { expandGitRows(roots) }
        else { expand(roots,depth:0) }
        if let selected, let row = (0..<outline.numberOfRows).first(where: { (outline.item(atRow:$0) as? SideNode)?.key == selected }) {
            outline.selectRowIndexes(IndexSet(integer: row),byExtendingSelection:false)
        }
        reloading = false
    }

    private func refreshSearchResults() {
        let groups = Dictionary(grouping: hits, by: \.path)
        let byPath = Dictionary(uniqueKeysWithValues: roots.map { ($0.key, $0) })
        var edits = [OutlineEdit](), newGroups = [SideNode]()
        let updated = groups.keys.sorted().map { path -> SideNode in
            let matches = groups[path]!
            guard let group = byPath[path] else {
                let node = SideNode(path, path, .group, children: matches.map(SideNode.searchHit))
                newGroups.append(node)
                return node
            }
            let old = group.children ?? []
            var byHit = [SearchHit: SideNode]()
            for node in old {
                if case let .hit(hit) = node.role { byHit[hit] = node }
            }
            let children = matches.map { byHit[$0] ?? SideNode.searchHit($0) }
            if let edit = OutlineEdit(group, from: old, to: children) { edits.append(edit) }
            return group
        }
        if let edit = OutlineEdit(nil, from: roots, to: updated) { edits.insert(edit, at: 0) }
        previousSearchGroups = Set(groups.keys)
        if !edits.isEmpty {
            applyEdits(edits) { for group in newGroups { outline.expandItem(group) } }
        }
    }

    private func refreshGitRows(_ updated: [SideNode]) {
        var edits = [OutlineEdit](), changed = [SideNode]()
        func reconcile(_ old: [SideNode], with incoming: [SideNode], parent: SideNode?) {
            var byKey = Dictionary(old.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
            let children = incoming.map { candidate -> SideNode in
                guard let node = byKey.removeValue(forKey: candidate.key), node.expandable == candidate.expandable else { return candidate }
                if node === candidate { return node } // Cached files of an immutable commit.
                if node.name != candidate.name || node.gitDetail != candidate.gitDetail { changed.append(node) }
                node.name = candidate.name
                node.role = candidate.role
                if candidate.children != nil || node.children != nil {
                    reconcile(node.children ?? [], with: candidate.items(in: git?.fileTree), parent: node)
                }
                return node
            }
            if let edit = OutlineEdit(parent, from: old, to: children) {
                if let first = children.first, case .changeRange = first.role, !old.isEmpty, first !== old.first {
                    keepVisibleChangesInPages(children)
                }
                edits.append(edit)
            } else if let parent, parent.children == nil {
                parent.children = children
            }
        }
        reconcile(roots, with: updated, parent: nil)
        if !edits.isEmpty { applyEdits(edits) { expandGitRows(roots) } }
        let rows = IndexSet(changed.map { outline.row(forItem: $0) }.filter { $0 >= 0 })
        if !rows.isEmpty { outline.reloadData(forRowIndexes: rows, columnIndexes: IndexSet(integer: 0)) }
    }

    private func keepVisibleChangesInPages(_ pages: [SideNode]) {
        // Crossing a page-size threshold can move every visible file under a new disclosure row.
        guard let first = pages.first, case let .changeRange(repo, changes, range, _) = first.role else { return }
        let prefix = SideNode.changeListKey(changes[range.lowerBound], repo: repo) + "|"
        var keys = Set(visibleRowOffsets(in: outline.visibleRect).keys)
        if let selected = outline.item(atRow: outline.selectedRow) as? SideNode { keys.insert(selected.key) }
        let paths = Set(keys.filter { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) })
        guard !paths.isEmpty else { return }
        func mark(_ nodes: [SideNode]) {
            for node in nodes {
                guard case let .changeRange(_, changes, range, _) = node.role else { return }
                if changes[range].contains(where: { paths.contains($0.path) }) {
                    gitExpansion[node.key] = true
                    mark(node.items(in: git?.fileTree))
                }
            }
        }
        mark(pages)
    }

    private func expandGitRows(_ nodes: [SideNode]) {
        for node in nodes where node.expandable {
            let normallyOpen: Bool
            switch node.role {
            case .repository: normallyOpen = true
            case .group: normallyOpen = !node.key.hasSuffix("|history")
            default: normallyOpen = false
            }
            guard gitExpansion[node.key] ?? normallyOpen else { continue }
            if !outline.isItemExpanded(node) { outline.expandItem(node) }
            expandGitRows(node.items(in: git?.fileTree))
        }
    }

    private func refreshFiles(previous: GitFileTree?) {
        guard let root = roots.first else { return }
        let tree = displayedFileTree
        var edits = [OutlineEdit]()
        collectEdits(in: root, tree: tree, edits: &edits)
        if !edits.isEmpty { applyEdits(edits) }

        var rows = IndexSet()
        outline.enumerateAvailableRowViews { _, row in
            if row >= 0, let node = self.outline.item(atRow: row) as? SideNode,
               FileBadge(node, in: previous) != FileBadge(node, in: tree) { rows.insert(row) }
        }
        if !rows.isEmpty { outline.reloadData(forRowIndexes: rows, columnIndexes: IndexSet(integer: 0)) }
    }

    private struct OutlineEdit {
        let parent: SideNode?
        let children: [SideNode]
        var removed = IndexSet(), inserted = IndexSet()

        init?(_ parent: SideNode?, from old: [SideNode], to children: [SideNode]) {
            guard !old.elementsEqual(children, by: { $0 === $1 }) else { return nil }
            self.parent = parent
            self.children = children
            for change in children.map(ObjectIdentifier.init).difference(from: old.map(ObjectIdentifier.init)) {
                switch change {
                case let .remove(index, _, _): removed.insert(index)
                case let .insert(index, _, _): inserted.insert(index)
                }
            }
        }
    }

    private func collectEdits(in parent: SideNode, tree: GitFileTree?, edits: inout [OutlineEdit]) {
        guard case let .directory(url) = parent.role, let old = parent.children else { return }
        let byPath = Dictionary(uniqueKeysWithValues: old.map { ($0.key, $0) })
        let children = SideNode.directoryItems(at: url, tree: tree).map { candidate in
            guard let existing = byPath[candidate.key], existing.expandable == candidate.expandable else { return candidate }
            existing.role = candidate.role
            return existing
        }
        if let edit = OutlineEdit(parent, from: old, to: children) { edits.append(edit) }
        for child in children where child.children != nil { collectEdits(in: child, tree: tree, edits: &edits) }
    }

    private func applyEdits(_ edits: [OutlineEdit], expandNewItems: () -> Void = {}) {
        outline.preservingViewport = true
        defer { outline.preservingViewport = false }
        let visibleEdits = edits.filter { $0.parent == nil || outline.isItemExpanded($0.parent) }
        let viewport = outline.visibleRect
        let offsets = visibleEdits.isEmpty ? [:] : visibleRowOffsets(in: viewport)
        let selected = (outline.item(atRow: outline.selectedRow) as? SideNode)?.key
        if !visibleEdits.isEmpty { outline.beginUpdates() }
        for edit in edits {
            if let parent = edit.parent { parent.children = edit.children }
            else { roots = edit.children }
        }
        guard !visibleEdits.isEmpty else { return }
        for edit in visibleEdits {
            if !edit.removed.isEmpty { outline.removeItems(at: edit.removed, inParent: edit.parent, withAnimation: []) }
            if !edit.inserted.isEmpty { outline.insertItems(at: edit.inserted, inParent: edit.parent, withAnimation: []) }
        }
        outline.endUpdates()
        expandNewItems()
        if let selected, (outline.item(atRow: outline.selectedRow) as? SideNode)?.key != selected {
            if let row = (0..<outline.numberOfRows).first(where: { (outline.item(atRow: $0) as? SideNode)?.key == selected }) {
                outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            } else {
                outline.deselectAll(nil)
            }
        }
        if !offsets.isEmpty {
            var origin = viewport.origin
            // Keep the first surviving visible row at its previous height on screen.
            for row in 0..<outline.numberOfRows {
                guard let node = outline.item(atRow: row) as? SideNode, let offset = offsets[node.key] else { continue }
                origin.y = outline.rect(ofRow: row).minY - offset
                break
            }
            if let clip = outline.enclosingScrollView?.contentView {
                clip.restoreOrigin(clip.convert(origin, from: outline))
            }
        }
    }
    func reveal(_ url: URL, centerSelectedRow: Bool = false) {
        guard section == .files, let top = roots.first, url.path.hasPrefix(top.key + "/") else { return }
        var node = top
        for component in url.path.dropFirst(top.key.count+1).split(separator:"/") {
            outline.expandItem(node)
            guard let child = node.items(in: git?.fileTree).first(where:{ $0.name == component }) else { return }
            node = child
        }
        let row = outline.row(forItem:node)
        guard row >= 0 else { return }
        if row == outline.selectedRow && !centerSelectedRow {
            outline.scrollRowToVisible(row)
            return
        }
        outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        guard let scroll = outline.enclosingScrollView else { return }
        outline.layoutSubtreeIfNeeded()
        let clip = scroll.contentView
        var viewport = clip.bounds
        let rowRect = clip.convert(outline.rect(ofRow: row), from: outline)
        viewport.origin.y = rowRect.midY - viewport.height / 2
        clip.scroll(to: clip.constrainBoundsRect(viewport).origin)
        scroll.reflectScrolledClipView(clip)
    }
    var expandedDirectoryPaths: Set<String> {
        Set((0..<outline.numberOfRows).compactMap { row in
            guard let node = outline.item(atRow: row) as? SideNode, outline.isItemExpanded(node) else { return nil }
            switch node.role {
            case let .directory(url), let .untrackedDirectory(_, url): return url.path
            default: return nil
            }
        })
    }
    private var previousSearchGroups = Set<String>()
    private func gitRoots() -> [SideNode] {
        count.stringValue = ""
        guard let git, let folder else { return [SideNode(gitMessage ?? tr("Loading repositories…"), "git-message", .message)] }
        var nodes = [SideNode]()
        for state in git.repositories {
            let groups = gitGroups(for: state)
            if state.contains(folder.path) {
                nodes += groups
                count.stringValue = state.branch
            } else {
                nodes.append(SideNode(workspaceRelativePath(of: state.repo, from: folder), state.repo.path,
                                      .repository(state.branch), children: groups))
            }
        }
        for error in git.errors { nodes.append(SideNode(error, error, .message)) }
        return nodes.isEmpty ? [SideNode(tr("No Git repositories in this folder"), "git-message", .message)] : nodes
    }

    private func gitGroups(for state: GitState) -> [SideNode] {
        let repo = state.repo
        var groups = [SideNode]()
        for area in [Change.Area.staged, .working, .untracked] {
            let changes = state.changes.filter { $0.area == area }
            if !changes.isEmpty {
                let count = changes.contains(where: \.isUntrackedDirectory)
                    ? (changes.count == 1 ? tr("1 item") : tr("%ld items", changes.count)) : String(changes.count)
                groups.append(SideNode("\(area.title)  ·  \(count)", "\(repo.path)|\(area.rawValue)", .group,
                                       children: SideNode.changeNodes(changes, repo: repo)))
            }
        }
        if state.changes.isEmpty { groups.append(SideNode(tr("Working tree clean"), "\(repo.path)|clean", .message)) }
        if !state.commits.isEmpty {
            let commits = state.commits.map { commit in
                let key = "\(repo.path)|\(commit.id)"
                return SideNode(commit.title, key, .commit(repo, commit), children: commitCache[key])
            }
            groups.append(SideNode(tr("Recent Commits"), "\(repo.path)|history", .group, children: commits))
        }
        return groups
    }

    func loadedCommit(_ id: String, repo: URL, changes: [Change]) {
        commitCache["\(repo.path)|\(id)"] = SideNode.changeNodes(changes, repo: repo)
        if section == .git { reload() }
    }
    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int { (item as? SideNode)?.items(in: git?.fileTree).count ?? roots.count }
    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any { ((item as? SideNode)?.items(in: git?.fileTree) ?? roots)[index] }
    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool { (item as? SideNode)?.expandable == true }
    func outlineViewItemDidExpand(_ notification: Notification) {
        guard let node = notification.userInfo?["NSObject"] as? SideNode else { return }
        switch node.role {
        case let .commit(repo, commit) where node.children == nil: onCommit?(repo, commit)
        case let .directory(url), let .untrackedDirectory(_, url):
            if let tree = git?.fileTree, tree.untrackedChildren[url.path] == nil, tree.coversUntrackedDirectory(url.path) {
                onExpandDirectory?()
            }
        default: break
        }
    }
    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? SideNode else { return nil }
        switch node.role {
        case .directory, .file:
            let icon = node.expandable ? ("folder", Palette.muted) : kindIcon(node.name)
            let badge = FileBadge(node, in: git?.fileTree)
            let row = rowView(node.name, icon: icon.0, color: icon.1, detail: badge?.text,
                              detailColor: badge?.color, detailSize: badge?.fontSize ?? 10)
            row.toolTip = badge?.toolTip ?? node.name
            return row
        case let .repository(branch): return rowView(node.name, icon: "folder", detail: branch, truncatesDetail: true)
        case .untrackedDirectory: return rowView(node.name, icon: "folder", detail: "U", detailColor: Palette.green)
        case .changeRange: return rowView(node.name, icon: "list.bullet", color: Palette.muted)
        case .group: return rowView(node.name,heading:true)
        case .message: return rowView(node.name,color:Palette.muted)
        case .hit: return rowView(node.name)
        case let .change(_, change):
            let color = change.flag == "D" ? Palette.red : Palette.green
            return rowView(node.name, icon: "doc", color: color, detail: change.flag, detailColor: color)
        case let .commit(_, c): return rowView(c.title, icon:"clock", color:Palette.blue,detail:String(c.id.prefix(7)))
        }
    }
    @objc func click() { activate(pin:false) }
    @objc func doubleClick() { activate(pin:true) }
    private func activate(pin: Bool, keyboard: Bool = false) {
        let row = !keyboard && outline.clickedRow >= 0 ? outline.clickedRow : outline.selectedRow
        guard !reloading, row >= 0, let node = outline.item(atRow: row) as? SideNode else { return }
        if node.expandable {
            if outline.isItemExpanded(node) { outline.collapseItem(node) } else { outline.expandItem(node) }
        } else { onOpen?(node,pin) }
    }
}
