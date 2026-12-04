import AppKit

final class FileBrowser: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate, NSSearchFieldDelegate {
    let content = NSView()
    let editor = FileEditor()
    private let navigator = NSView()
    private let hint = label("Select a file to open", size: 13, color: .secondaryLabelColor)
    private let outline = NSOutlineView()
    private let search = NSSearchField()
    private let note = label("", size: 11, color: .secondaryLabelColor)
    private let rootName = label("", size: 12, weight: .medium, color: .secondaryLabelColor, mono: true)
    private var root: FileNode?
    private var hits: [FileNode]?
    private var work: Operation?
    private let queue = OperationQueue()
    private var savedExpansion: [String: Set<String>] = [:]
    private var restoring = false
    var select: ((String?) -> Void)?
    var dirty: ((String) -> Bool)?
    /// Called after a file or folder moved to the Trash, with its path and whether it was a folder.
    var removed: ((String, Bool) -> Void)?
    private var activePath: String?
    override init() {
        super.init()
        queue.maxConcurrentOperationCount = 1; queue.qualityOfService = .userInitiated
        let title = padded(stack([label("Files", size: 19, weight: .semibold), spacer(),
                                  button("", "doc.badge.plus", target: self, action: #selector(newFile))]))
        search.placeholderString = "Find a file by name or path"; search.delegate = self
        search.sendsSearchStringImmediately = true
        let col = NSTableColumn(identifier: .init("path"))
        outline.addTableColumn(col); outline.outlineTableColumn = col
        outline.headerView = nil; outline.rowHeight = 25; outline.indentationPerLevel = 14
        outline.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        outline.dataSource = self; outline.delegate = self
        outline.target = self; outline.action = #selector(clicked)
        outline.usesAlternatingRowBackgroundColors = false
        outline.setAccessibilityLabel("Worktree files")
        let menu = NSMenu()
        menu.addItem(withTitle: "Reveal in Finder", action: #selector(revealClicked), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Copy Path", action: #selector(copyPathClicked), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Move to Trash…", action: #selector(trashClicked), keyEquivalent: "").target = self
        outline.menu = menu
        let scroll = NSScrollView(); scroll.documentView = outline
        scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true
        pin(vertical([title, padded(search, y: 4), padded(rootName, y: 6), rule(), scroll, rule(), padded(note, y: 7)]), in: navigator)
        let divider = NSBox(); divider.boxType = .separator
        for view in [navigator, divider, editor.content] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
            view.topAnchor.constraint(equalTo: content.topAnchor).isActive = true
            view.bottomAnchor.constraint(equalTo: content.bottomAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            navigator.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            navigator.widthAnchor.constraint(equalToConstant: 230),
            divider.leadingAnchor.constraint(equalTo: navigator.trailingAnchor),
            divider.widthAnchor.constraint(equalToConstant: 1),
            editor.content.leadingAnchor.constraint(equalTo: divider.trailingAnchor),
            editor.content.trailingAnchor.constraint(equalTo: content.trailingAnchor)
        ])
        hint.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(hint, positioned: .below, relativeTo: editor.content)
        NSLayoutConstraint.activate([
            hint.centerXAnchor.constraint(equalTo: editor.content.centerXAnchor),
            hint.centerYAnchor.constraint(equalTo: editor.content.centerYAnchor)
        ])
        editor.didEdit = { [weak self] in self?.outline.needsDisplay = true }
        editor.openPath = { [weak self] in self?.select?($0) }
        editor.content.isHidden = true
    }
    func showRoot(_ url: URL) {
        if root?.url != url {
            work?.cancel(); search.stringValue = ""; hits = nil; activePath = nil
            root = FileNode(url, path: "", folder: true, link: false)
            rootName.stringValue = url.lastPathComponent; rootName.toolTip = url.path
            refreshTree()
        }
    }
    func show(_ draft: FileDraft?, path: String?, error: String? = nil) {
        activePath = path; editor.content.isHidden = path == nil; hint.isHidden = path != nil
        selectActiveRow()
        if let path { editor.show(draft, path: path, error: error) }
        else { editor.show(nil, path: ""); reloadTreeKeepingExpansion(); if !search.stringValue.isEmpty { beginSearch() } }
    }
    func onDiskChange() {
        if activePath != nil { editor.checkDisk() }
        if hits == nil { refreshTree() }
    }
    private func refreshTree() {
        guard let old = root else { return }
        root = FileNode(old.url, path: "", folder: true, link: false)
        reloadTreeKeepingExpansion()
        if hits == nil { note.stringValue = "Worktree files · Hidden files included" }
    }
    private func reloadTreeKeepingExpansion() {
        restoring = true
        outline.reloadData()
        if let root, hits == nil {
            let expanded = savedExpansion[root.url.path] ?? []
            var row = 0
            while row < outline.numberOfRows {
                if let node = outline.item(atRow: row) as? FileNode, expanded.contains(node.path) {
                    outline.expandItem(node)
                }
                row += 1
            }
        }
        restoring = false
        selectActiveRow()
    }
    private func selectActiveRow() {
        if let activePath, let row = (0..<outline.numberOfRows).first(where: {
            (outline.item(atRow: $0) as? FileNode)?.path == activePath
        }) {
            outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        } else {
            outline.deselectAll(nil)
        }
    }
    private func children(_ item: Any?) -> [FileNode] {
        if item == nil, let hits { return hits }
        guard let node = item as? FileNode ?? root else { return [] }
        if let children = node.children { return children }
        do { node.children = try FileListing.children(node) }
        catch { note.stringValue = "Cannot read \(node.url.lastPathComponent)"; node.children = [] }
        return node.children ?? []
    }
    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int { children(item).count }
    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any { children(item)[index] }
    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool { (item as? FileNode)?.folder == true }
    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? FileNode else { return nil }
        let cell = NSTableCellView()
        let icon = NSImageView(image: NSImage(systemSymbolName: node.link ? "link" : node.folder ? "folder" : "doc.text",
                                              accessibilityDescription: nil)!)
        icon.contentTintColor = node.folder ? .systemBlue : .secondaryLabelColor
        let name = hits == nil ? node.url.lastPathComponent : node.path
        let text = label(name + (dirty?(node.path) == true ? "  •" : ""), size: 12, mono: !node.folder)
        cell.textField = text; cell.imageView = icon; cell.toolTip = node.path
        pin(stack([icon, text, spacer()], gap: 7), in: cell)
        return cell
    }
    func outlineViewItemDidExpand(_ n: Notification) { setExpanded(n, true) }
    func outlineViewItemDidCollapse(_ n: Notification) { setExpanded(n, false) }
    private func setExpanded(_ n: Notification, _ value: Bool) {
        guard !restoring, let root, let item = n.userInfo?["NSObject"] as? FileNode else { return }
        if value { savedExpansion[root.url.path, default: []].insert(item.path) }
        else { savedExpansion[root.url.path]?.remove(item.path) }
    }
    @objc private func clicked() {
        let row = outline.clickedRow >= 0 ? outline.clickedRow : outline.selectedRow
        guard row >= 0, let node = outline.item(atRow: row) as? FileNode else { return }
        if node.folder {
            if outline.isItemExpanded(node) { outline.collapseItem(node) } else { outline.expandItem(node) }
        } else if node.path != activePath { select?(node.path) }
    }
    private var clickedNode: FileNode? {
        let row = outline.clickedRow >= 0 ? outline.clickedRow : outline.selectedRow
        return row >= 0 ? outline.item(atRow: row) as? FileNode : nil
    }
    @objc private func revealClicked() {
        if let node = clickedNode { NSWorkspace.shared.activateFileViewerSelecting([node.url]) }
    }
    @objc private func copyPathClicked() {
        guard let node = clickedNode else { return }
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(node.path, forType: .string)
    }
    /// Moves a file or folder to the Trash after asking, so it can be put back from there.
    @objc private func trashClicked() {
        guard let node = clickedNode, !node.path.isEmpty, let window = content.window else { return }
        let name = node.url.lastPathComponent
        let unsaved = node.folder ? (dirtyPaths?(node.path) ?? false) : dirty?(node.path) == true
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Move “\(name)” to the Trash?"
        alert.informativeText = (node.folder ? "The folder \(node.path) and everything in it go to the Trash." : "\(node.path) goes to the Trash.")
            + (unsaved ? " Its unsaved changes in Hiterminal are discarded." : "") + " You can put it back from the Trash."
        alert.addButton(withTitle: "Cancel")
        let trash = alert.addButton(withTitle: "Move to Trash")
        trash.hasDestructiveAction = true
        alert.beginSheetModal(for: window) { [weak self] answer in
            guard let self, answer == .alertSecondButtonReturn else { return }
            do {
                try FileManager.default.trashItem(at: node.url, resultingItemURL: nil)
                self.note.stringValue = "Moved \(name) to the Trash"
                self.removed?(node.path, node.folder)
                if self.hits != nil { self.beginSearch() } else { self.refreshTree() }
            } catch {
                self.note.stringValue = "Could not move \(name) to the Trash: \(error.localizedDescription)"
            }
        }
    }
    /// Whether any file under a folder has unsaved changes.
    var dirtyPaths: ((String) -> Bool)?

    func controlTextDidChange(_ obj: Notification) { beginSearch() }
    private func beginSearch() {
        work?.cancel()
        let query = search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, let root else { hits = nil; refreshTree(); return }
        hits = []; outline.reloadData(); note.stringValue = "Searching worktree…"
        let operation = BlockOperation()
        operation.addExecutionBlock { [weak self, weak operation] in
            guard let operation, !operation.isCancelled else { return }
            let found = FileListing.search(root: root.url, query: query, update: { partial in
                DispatchQueue.main.async {
                    guard let self, !operation.isCancelled else { return }
                    self.hits = partial; self.reloadTreeKeepingExpansion()
                    self.note.stringValue = "Searching · \(partial.count) found"
                }
            }, cancelled: { operation.isCancelled })
            DispatchQueue.main.async {
                guard let self, !operation.isCancelled else { return }
                self.hits = found; self.reloadTreeKeepingExpansion()
                self.note.stringValue = found.count == 200 ? "First 200 matches · Refine search" :
                    found.isEmpty ? "No matching files" : "\(found.count) matching file\(found.count == 1 ? "" : "s")"
            }
        }
        work = operation; queue.addOperation(operation)
    }
    @objc private func newFile() {
        guard let root, let window = content.window else { return }
        let alert = NSAlert(); alert.messageText = "Open or create a file"
        alert.informativeText = "Enter a path relative to this worktree. Its parent folder must already exist."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.placeholderString = "config/.env.local"; alert.accessoryView = field; alert.window.initialFirstResponder = field
        alert.addButton(withTitle: "Open"); alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] result in
            guard result == .alertFirstButtonReturn, !field.stringValue.isEmpty else { return }
            let file = root.url.appendingPathComponent(field.stringValue)
            var isDir: ObjCBool = false
            if !FileManager.default.fileExists(atPath: file.deletingLastPathComponent().path, isDirectory: &isDir) || !isDir.boolValue {
                self?.note.stringValue = "Parent folder does not exist."; return
            }
            self?.select?(field.stringValue)
        }
    }
}
