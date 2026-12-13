import AppKit

class DocumentTab: NSObject {
    let url: URL
    let identity: String
    var title: String
    var pinned = false
    var dirty = false

    init(url: URL, identity: String, title: String) {
        self.url = url
        self.identity = identity
        self.title = title
    }
}

private final class TabHolder: NSView {
    var pinned = false
    var dirty = false
    var tabWidth: CGFloat = 0
}

enum OpenedContent {
    case text(String, DiskText?)
    case image(RasterImage?, ImageFileVersion?)
}

struct DocumentRequest {
    let target: Workbench.Target
    let id: String, url: URL, change: Change?

    var title: String { Self.title(for: target, url: url) }

    static func title(for target: Workbench.Target, url: URL) -> String {
        switch target {
        case .file: return url.lastPathComponent
        case let .patch(_, change): return "\(url.lastPathComponent) (\(change.area.title))"
        case let .blob(_, revision, _):
            return "\(url.lastPathComponent) (\(revision.isEmpty ? tr("Index") : String(revision.prefix(7))))"
        }
    }

    init(_ target: Workbench.Target) {
        self.target = target
        switch target {
        case let .file(file):
            url = file.resolvingSymlinksInPath().standardizedFileURL; id = "file|" + url.path; change = nil
        case let .patch(repo,c):
            url = repo.appendingPathComponent(c.path); id = "diff|\(repo.path)|\(c.area)|\(c.revision ?? "")|\(c.path)"; change = c
        case let .blob(repo,rev,path):
            url = repo.appendingPathComponent(path); id = "blob|\(repo.path)|\(rev)|\(path)"; change = nil
        }
    }

    func read() throws -> OpenedContent {
        let isImage = RasterImage.extensions.contains(url.pathExtension.lowercased())
        switch target {
        case .file:
            if isImage {
                let version = try ImageFileVersion(url)
                return .image(try? RasterImage(url: url), version)
            }
            let disk = try DiskText.read(url); return .text(disk.text,disk)
        case let .patch(repo,c):
            return .text(try GitState(repo:repo).diff(c), nil)
        case let .blob(repo, rev, path):
            let data = try ShellJob().run(Tools.git, ["show","\(rev):\(path)"], in:repo)
            return isImage ? .image(try? RasterImage(data: data), nil) : .text(try DiskText(data).text,nil)
        }
    }
}

extension Workbench {
    enum ExplorerReveal { case preserve, reveal, center }

    private var currentLocation: Location? {
        guard let doc = activeDocument, let target = targets[doc.identity] else { return nil }
        let cursor = current?.cursor ?? (line: 1, column: 1)
        return Location(target: target, line: cursor.line, column: cursor.column - 1)
    }
    private func rememberLocation() {
        guard let currentLocation else { return }
        back.append(currentLocation)
        if back.count > 150 { back.removeFirst() }; forward.removeAll()
    }
    func navigate(backwards: Bool) {
        let next = backwards ? back.popLast() : forward.popLast()
        guard let next else { return }
        if let place = currentLocation {
            if backwards { forward.append(place) } else { back.append(place) }
        }
        open(next.target,line:next.line,column:next.column,record:false)
    }
    func enqueueFile(_ url: URL) {
        queuedFiles.append((url, replacePreview: restoringSession == nil))
        if queuedFiles.count == 1 { openNextFile() }
    }
    private func openNextFile() {
        guard let file = queuedFiles.first else { return }
        let workspace = projectVersion
        open(.file(file.url), pin: true, replacePreview: file.replacePreview) { [weak self] in
            guard let self, self.projectVersion == workspace else { return }
            self.queuedFiles.removeFirst()
            if self.queuedFiles.isEmpty { self.queuedFiles = []; return }
            DispatchQueue.main.async {
                if self.projectVersion == workspace { self.openNextFile() }
            }
        }
    }
    func open(_ target: Target, line: Int? = nil, column: Int = 0, matchLength: Int? = nil, pin: Bool = false, record: Bool = true,
              explorerReveal: ExplorerReveal = .reveal, replacePreview: Bool = true, completion: (() -> Void)? = nil) {
        let request = DocumentRequest(target)
        loadVersion += 1; let version = loadVersion
        func activate(_ doc: DocumentTab) {
            if record, activeDocument !== doc || line != nil { rememberLocation() }
            if pin { doc.pinned = true }
            let editor = doc as? Editor
            if line != nil { editor?.showsSVGPreview = false }
            targets[request.id] = target; show(doc, explorerReveal: explorerReveal)
            if let line { editor?.go(line, column: column, matchLength: matchLength) }
        }
        if let old = documents.first(where:{ $0.identity == request.id }) {
            activate(old); refreshSelectedDocument(); completion?(); return
        }
        pendingOpen = target
        statusMessage.stringValue = tr("Opening…")
        DispatchQueue.global(qos:.userInitiated).async {
            let result = Result { try request.read() }
            DispatchQueue.main.async {
                defer { completion?() }
                guard self.loadVersion == version else { return }
                self.pendingOpen = nil
                self.statusMessage.stringValue = ""
                do {
                    if let restored = self.documents.first(where: { $0.identity == request.id }) {
                        activate(restored)
                        return
                    }
                    let doc = self.makeDocument(request, content: try result.get())
                    var replacedID: String?
                    if replacePreview, let preview = self.documents.firstIndex(where:{ !$0.pinned && !$0.dirty }) {
                        replacedID = self.documents[preview].identity
                        self.documents[preview] = doc
                    } else { self.documents.append(doc) }
                    activate(doc)
                    if let replacedID { self.forgetTarget(replacedID) }
                } catch { self.alert(error.localizedDescription) }
            }
        }
    }
    func makeDocument(_ request: DocumentRequest, content: OpenedContent) -> DocumentTab {
        switch content {
        case let .text(source, disk):
            let text = request.change != nil && source.isEmpty ? tr("No text differences") : source
            let editor = Editor(url: request.url, identity: request.id, title: request.title, source: text,
                                disk: disk, change: request.change, patch: request.change != nil)
            editor.showingEmptyDiff = request.change != nil && source.isEmpty
            wire(editor)
            return editor
        case let .image(image, version):
            return ImageDocument(url: request.url, identity: request.id, title: request.title, image: image, diskVersion: version)
        }
    }
    private func wire(_ doc: Editor) {
        doc.onChange = { [weak self, weak doc] contentChanged in
            guard let self else { return }
            self.statusMessage.stringValue = ""
            if let doc { self.updateTabs(changed: doc) }
            self.updateStatus()
            if contentChanged, let doc, self.current === doc {
                if doc.showsSVGPreview { self.imagePreview.showSVG(doc.text.string, name: doc.title) }
                self.refreshLineChanges()
            }
        }
        doc.onCursor = { [weak self,weak doc] in if self?.current === doc { self?.updateStatus() } }
        doc.onDiffLine = { [weak self,weak doc] line in
            guard let self, let doc, let change = doc.change, let target = self.targets[doc.identity],
                  case let .patch(repo,_) = target else { return }
            if change.area == .commit || change.area == .staged {
                self.open(.blob(repo,change.revision ?? "",change.path),line:line,pin:true)
            } else { self.open(.file(doc.url),line:line,pin:true) }
        }
    }
    func show(_ doc: DocumentTab?, explorerReveal: ExplorerReveal = .reveal) {
        activeDocument = doc
        updateBranch()
        crumbBar.isHidden = doc == nil
        let editor = current
        let previewingSVG = editor?.showsSVGPreview == true
        updatePreviewButton()
        if let url = breadcrumbURL, let root {
            let path = workspaceRelativePath(of: url, from: root)
            crumb.stringValue = path.components(separatedBy: "/").joined(separator: "    ›    ") + (editor?.isPatch == true ? "    ›    Diff" : "")
        }
        editorHost.subviews.forEach { $0.removeFromSuperview() }
        if let imageDoc = doc as? ImageDocument {
            editorHost.place(imagePreview)
            imagePreview.show(imageDoc.image, name: imageDoc.title)
            window.makeFirstResponder(imagePreview)
        } else if let editor, previewingSVG {
            editorHost.place(imagePreview)
            imagePreview.showSVG(editor.text.string, name: editor.title)
            window.makeFirstResponder(imagePreview)
        } else {
            imagePreview.clear()
            editorHost.place(editor?.view ?? welcome)
            if let editor { window.makeFirstResponder(editor.text); editor.becameVisible() }
        }
        updateWordWrap()
        updateTabs(); updateStatus()
        refreshLineChanges()
        if let doc, explorerReveal != .preserve { side.reveal(doc.url, centerSelectedRow: explorerReveal == .center) }
    }
    func updatePreviewButton() {
        let editor = current
        let previewingSVG = editor?.showsSVGPreview == true
        previewButton.isHidden = editor?.supportsSVGPreview != true
        previewButton.image = symbol(previewingSVG ? "chevron.left.forwardslash.chevron.right" : "eye", size: 13)
        let action = previewingSVG ? tr("View SVG Source") : tr("Preview SVG")
        previewButton.toolTip = action
        previewButton.setAccessibilityLabel(action)
    }
    var breadcrumbURL: URL? {
        guard let activeDocument else { return nil }
        if case let .file(openedURL)? = targets[activeDocument.identity] { return openedURL }
        return activeDocument.url
    }
    func copyRelativePath(of url: URL) {
        guard let root else { return }
        let path = workspaceRelativePath(of: url, from: root)
        pathPasteboard.clearContents()
        if pathPasteboard.setString(path, forType: .string) { statusMessage.stringValue = tr("Relative path copied") }
    }
    private func tabHolder(for doc: DocumentTab) -> TabHolder {
        let selected = activeDocument === doc
        let button = ActionButton("  " + doc.title,icon:(doc as? Editor)?.isPatch == true ? "plus.forwardslash.minus" : kindIcon(doc.url.path).0,
                                  tip:doc.url.path,size:13) { [weak self,weak doc] in
            guard let self, let doc else { return }
            self.loadVersion += 1
            if self.activeDocument !== doc { self.rememberLocation() }
            if let event = NSApp.currentEvent, [.leftMouseDown, .leftMouseUp].contains(event.type), event.clickCount == 2 {
                doc.pinned = true
            }
            self.show(doc, explorerReveal: .center); self.refreshSelectedDocument()
        }
        let font = NSFont.systemFont(ofSize:12)
        button.font = doc.pinned ? font : NSFontManager.shared.convert(font,toHaveTrait:.italicFontMask)
        button.contentTintColor = selected ? Palette.text : Palette.muted
        let close = ActionButton(icon:doc.dirty ? "circle.fill" : "xmark",tip:tr("Close %@", doc.title),size:doc.dirty ? 7 : 9) { [weak self,weak doc] in
            if let doc { self?.close(doc) }
        }
        let row = stack([button,close],spacing:9)
        row.edgeInsets = .init(top:0,left:11,bottom:0,right:10)
        let holder = TabHolder()
        let menu = tabMenu(for: doc)
        for view in [holder, row, button, close] as [NSView] { view.menu = menu }
        holder.pinned = doc.pinned
        holder.dirty = doc.dirty
        holder.fill(selected ? Palette.canvas : Palette.chrome); holder.place(row)
        let w = max(90,ceil(row.fittingSize.width))
        holder.tabWidth = w
        holder.width(w); holder.height(35)
        if selected {
            let border = NSView(); border.fill(Palette.blue); border.translatesAutoresizingMaskIntoConstraints = false; holder.addSubview(border)
            border.menu = menu
            NSLayoutConstraint.activate([border.topAnchor.constraint(equalTo:holder.topAnchor),border.leadingAnchor.constraint(equalTo:holder.leadingAnchor),
                border.trailingAnchor.constraint(equalTo:holder.trailingAnchor),border.heightAnchor.constraint(equalToConstant:2)])
        }
        return holder
    }
    func updateTabs(changed doc: DocumentTab? = nil) {
        if let doc {
            guard let index = documents.firstIndex(where: { $0 === doc }),
                  index < tabs.arrangedSubviews.count,
                  let old = tabs.arrangedSubviews[index] as? TabHolder,
                  old.dirty != doc.dirty || old.pinned != doc.pinned else { return }
            let holder = tabHolder(for: doc)
            tabs.removeArrangedSubview(old)
            old.removeFromSuperview()
            tabs.insertArrangedSubview(holder, at: index)
            tabs.frame.size.width += holder.tabWidth - old.tabWidth
            return
        }
        tabs.arrangedSubviews.forEach { tabs.removeArrangedSubview($0); $0.removeFromSuperview() }
        var width: CGFloat = 0, selectedFrame = NSRect.zero
        for doc in documents {
            let holder = tabHolder(for: doc)
            let w = holder.tabWidth
            if activeDocument === doc {
                selectedFrame = NSRect(x:width,y:0,width:w,height:35)
            }
            tabs.addArrangedSubview(holder); width += w+1
        }
        tabs.frame = NSRect(x:0,y:0,width:width,height:35)
        if !selectedFrame.isEmpty { tabs.scrollToVisible(selectedFrame) }
    }
    func updateStatus() {
        if let doc = activeDocument as? ImageDocument {
            conflictBar.isHidden = true
            position.stringValue = doc.image.map { "\(Int($0.size.width)) × \(Int($0.size.height)) px" } ?? ""
            format.stringValue = doc.url.pathExtension.uppercased()
            return
        }
        guard let doc = current else {
            conflictBar.isHidden = true; position.stringValue = ""; format.stringValue = ""; return
        }
        conflictBar.isHidden = !doc.conflict
        position.stringValue = doc.showsSVGPreview ? "" : tr("Line %ld, Column %ld", doc.cursor.line, doc.cursor.column)
        let encoding = doc.base?.encoding
        let codec = encoding == .utf16LittleEndian ? "UTF-16 LE" : encoding == .utf16BigEndian ? "UTF-16 BE" : "UTF-8"
        format.stringValue = (doc.base == nil ? tr("Read-only") : "\(codec)     \(doc.base?.crlf == true ? "CRLF" : "LF")") + "     " + (doc.isPatch ? "Diff" : doc.url.pathExtension.uppercased())
    }
    private enum TabAction: Int { case close, others, right, all }

    private func tabMenu(for doc: DocumentTab) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        func add(_ action: TabAction, _ title: String, enabled: Bool = true) {
            let item = menu.addItem(withTitle: title, action: #selector(handleTabMenu(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = doc
            item.tag = action.rawValue
            item.isEnabled = enabled
        }
        add(.close, tr("Close"))
        add(.others, tr("Close Others"), enabled: documents.count > 1)
        add(.right, tr("Close Tabs to the Right"), enabled: documents.last !== doc)
        add(.all, tr("Close All"))
        return menu
    }

    @objc private func handleTabMenu(_ item: NSMenuItem) {
        guard let doc = item.representedObject as? DocumentTab,
              let action = TabAction(rawValue: item.tag) else { return }
        close(doc, action: action)
    }

    func close(_ doc: DocumentTab) { close(doc, action: .close) }

    private func close(_ doc: DocumentTab, action: TabAction) {
        guard let index = documents.firstIndex(of: doc) else { return }
        let closing: [DocumentTab]
        switch action {
        case .close: closing = [doc]
        case .others: closing = documents.filter { $0 !== doc }
        case .right: closing = Array(documents.dropFirst(index + 1))
        case .all: closing = documents
        }
        // Confirm the entire batch before removing any tabs.
        guard !closing.isEmpty, closing.allSatisfy(confirmClosing) else { return }
        loadVersion += 1
        removeTabs(closing)
    }
    private func forgetTarget(_ id: String) {
        targets.removeValue(forKey: id)
        restoringSession?.tabs.removeAll { DocumentRequest($0.target).id == id }
    }
    private func removeTabs(_ closing: [DocumentTab]) {
        guard !closing.isEmpty else { return }
        let removed = Set(closing)
        let next = documents.drop(while: { $0 !== activeDocument }).first { !removed.contains($0) }
        documents.removeAll { removed.contains($0) }
        for doc in closing { forgetTarget(doc.identity) }
        if let activeDocument, removed.contains(activeDocument) {
            show(next ?? documents.last)
        } else { updateTabs() }
    }
    func trashFile(_ url: URL) {
        // Resolve the parent only. Trashing a symlink must move the link itself.
        let parent = url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        guard let root, parent.pathComponents.starts(with: root.pathComponents) else { return }
        let file = parent.appendingPathComponent(url.lastPathComponent, isDirectory: false)
        func usesFile(_ target: Target) -> Bool {
            switch target {
            case let .file(opened):
                return opened.path == file.path || opened.resolvingSymlinksInPath().path == file.path
            case let .patch(repo, change) where change.area == .working || change.area == .untracked:
                return repo.appendingPathComponent(change.path).path == file.path
            default: return false
            }
        }
        let tabs = documents.filter { targets[$0.identity].map(usesFile) == true }
        guard tabs.allSatisfy(confirmClosing) else { return }
        do {
            let type = try FileManager.default.attributesOfItem(atPath: file.path)[.type] as? FileAttributeType
            guard type == .typeRegular || type == .typeSymbolicLink else { throw CyberPeekError(tr("Select a file to move to the Trash.")) }
            let remainingBack = back.filter { !usesFile($0.target) }
            let remainingForward = forward.filter { !usesFile($0.target) }
            let cancelOpen = pendingOpen.map(usesFile) == true
            try moveToTrash(file)
            if cancelOpen { loadVersion += 1 }
            back = remainingBack
            forward = remainingForward
            removeTabs(tabs)
            statusMessage.stringValue = tr("Moved “%@” to the Trash", file.lastPathComponent)
            refresh(changedPaths: [file.path])
        } catch {
            alert(error.localizedDescription)
        }
    }
    func confirmClosing(_ tab: DocumentTab) -> Bool {
        guard let doc = tab as? Editor, doc.dirty else { return true }
        let alert = NSAlert(); alert.messageText = tr("Save changes to %@?", doc.title)
        alert.addButton(withTitle:tr("Save")); alert.addButton(withTitle:tr("Cancel")); alert.addButton(withTitle:tr("Discard Changes"))
        switch alert.runModal() {
        case .alertFirstButtonReturn: do { try doc.save(); return true } catch { self.alert(error.localizedDescription); return false }
        case .alertThirdButtonReturn: return true
        default: return false
        }
    }
    func save() {
        guard let current, current.dirty else { return }
        do { try current.save(); statusMessage.stringValue = tr("Saved") }
        catch { updateStatus(); if current.conflict { compareConflict() } else { alert(error.localizedDescription) } }
    }
    func alert(_ message: String) {
        let panel = NSAlert(); panel.messageText = message
        panel.addButton(withTitle: tr("OK"))
        if window.attachedSheet == nil { panel.beginSheetModal(for:window,completionHandler:nil) }
        else { statusMessage.stringValue = message }
    }
    private func refreshSelectedDocument() {
        guard let doc = current, case let .patch(repo, change)? = targets[doc.identity], change.revision == nil else { checkDisk(); return }
        let token = loadVersion
        DispatchQueue.global(qos:.utility).async {
            let result = try? GitState(repo:repo).diff(change)
            DispatchQueue.main.async {
                if self.current === doc, self.loadVersion == token, let result { doc.setPatch(result) }
            }
        }
    }
    func checkDisk() {
        if let image = activeDocument as? ImageDocument, case .file? = targets[image.identity] {
            diskVersion += 1
            let token = diskVersion, previous = image.diskVersion
            DispatchQueue.global(qos: .utility).async {
                let version = try? ImageFileVersion(image.url)
                guard version != previous else { return }
                let updated = try? RasterImage(url: image.url)
                DispatchQueue.main.async {
                    guard self.diskVersion == token, self.activeDocument === image else { return }
                    image.diskVersion = version
                    image.image = updated
                    self.imagePreview.show(updated, name: image.title)
                    self.updateStatus()
                }
            }
            return
        }
        guard let doc = current, let base = doc.base else { return }
        diskVersion += 1; let token = diskVersion
        DispatchQueue.global(qos:.utility).async {
            let disk = try? DiskText.read(doc.url)
            DispatchQueue.main.async {
                guard self.diskVersion == token, self.current === doc, doc.base?.data == base.data else { return }
                if let disk, disk.data == base.data { doc.conflict = false }
                else if let disk, !doc.dirty { doc.base = disk; doc.replace(disk.text) }
                else { doc.conflict = true }
                self.updateStatus()
            }
        }
    }
    func saveCopy() {
        guard let doc = current, let base = doc.base else { return }
        let panel = NSSavePanel()
        panel.prompt = tr("Save")
        let filename = doc.url.deletingPathExtension().lastPathComponent + tr(" copy")
        panel.nameFieldStringValue = doc.url.pathExtension.isEmpty ? filename : filename + "." + doc.url.pathExtension
        panel.directoryURL = doc.url.deletingLastPathComponent()
        panel.beginSheetModal(for:window) { result in
            guard result == .OK, let target = panel.url else { return }
            do {
                let data = try base.encoded(doc.text.string)
                try data.write(to:target,options:.atomic)
                self.statusMessage.stringValue = tr("Copy saved")
            } catch { self.alert(error.localizedDescription) }
        }
    }
    func compareConflict() {
        guard let doc = current, let base = doc.base else { return }
        guard FileManager.default.fileExists(atPath:doc.url.path) else {
            let panel = NSAlert()
            panel.messageText = tr("File Removed from Disk")
            panel.informativeText = tr("Your edits are still in the editor. You can save them as a copy.")
            panel.addButton(withTitle:tr("Save a Copy…")); panel.addButton(withTitle:tr("Keep Viewing"))
            panel.beginSheetModal(for:window) { if $0 == .alertFirstButtonReturn { self.saveCopy() } }
            return
        }
        do {
            let disk = try DiskText.read(doc.url)
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
            defer { try? FileManager.default.removeItem(at:directory) }
            try disk.text.write(to:directory.appendingPathComponent("disk"),atomically:true,encoding:.utf8)
            try doc.text.string.write(to:directory.appendingPathComponent("editor"),atomically:true,encoding:.utf8)
            let diff = try ShellJob().run(Tools.git,["diff","--no-index","--no-color","--no-ext-diff","--","disk","editor"],in:directory,success:[0,1])
            let panel = NSAlert(); panel.messageText = tr("Compare %@", doc.title)
            panel.informativeText = tr("Red shows the version on disk. Green shows your edits.")
            let preview = Editor(url:doc.url,identity:"compare",title:"",source:String(decoding:diff,as:UTF8.self),patch:true)
            preview.view.frame.size = NSSize(width:640,height:350); panel.accessoryView = preview.view
            panel.addButton(withTitle:tr("Keep Editing")); panel.addButton(withTitle:tr("Load Disk Version")); panel.addButton(withTitle:tr("Save My Version"))
            panel.beginSheetModal(for:window) { result in
                _ = preview
                switch result {
                case .alertSecondButtonReturn: doc.base = disk; doc.replace(disk.text)
                case .alertThirdButtonReturn:
                    doc.base = disk
                    do { try doc.save() } catch { doc.base = base; self.alert(error.localizedDescription) }
                default: break
                }
                self.updateStatus(); self.updateTabs()
            }
        } catch { alert(error.localizedDescription) }
    }
}
