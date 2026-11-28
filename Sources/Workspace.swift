import AppKit

enum Panel: String, Codable, CaseIterable { case terminal, diff, files
    init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer().decode(String.self)
        self = value == "env" ? .files : Panel(rawValue: value) ?? .terminal
    } }
struct Preferences: Codable {
    var path: String
    var panel: Panel = .terminal
    var filePath: String?
    var env: String? // Reads the file selection from version 0.1.
    var claudeTabs: [SavedClaudeTab]? // Claude tabs to resume when the worktree opens again.
}

final class Worktree {
    let repo: GitRepository
    var prefs: Preferences
    var deck: TerminalDeck?
    var drafts: [String: FileDraft] = [:]
    var branch = ""
    init(_ repo: GitRepository, _ prefs: Preferences) { self.repo = repo; self.prefs = prefs }
}

final class Workspace: NSObject, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1060, height: 710),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                          backing: .buffered, defer: false)
    private var states: [String: Worktree] = [:]
    private var saved: [Preferences] = []
    private var current: Worktree?
    private var watcher: ChangeWatch?
    private let gitQueue = DispatchQueue(label: "Hiterminal.git", qos: .userInitiated)
    private var pending: DispatchWorkItem?, request = 0
    private var busy = false, queued = false
    private let projects = NSTableView()
    private var refreshingProjects = false
    private let separate: Bool
    private var sidebar: NSView?
    private var sidebarButton: NSButton?
    private var mainLeading: NSLayoutConstraint?
    private var sidebarLeading: NSLayoutConstraint?
    var openInNewWindow: ((URL) -> Void)?
    var didBecomeKey: (() -> Void)?
    var didClose: (() -> Void)?
    var closeMainWindow: (() -> Void)?
    private let branchLabel = label("", size: 12, color: .secondaryLabelColor, mono: true)
    private let body = NSView(), stage = NSView(), inspector = NSView()
    private let diff = DiffPane(), files = FileBrowser()
    private let panelTabs = NSSegmentedControl(labels: ["CLI", "Diff", "Files"],
                                                trackingMode: .selectOne, target: nil, action: nil)
    private var welcome: NSView!, terminalPage: NSView!
    private var toolbarDelegate: ToolbarItems!
    var hasDirtyDrafts: Bool { states.values.contains { $0.drafts.values.contains { $0.dirty } } }

    init(separate: Bool = false) {
        self.separate = separate
        super.init()
        window.title = "Hiterminal"; window.titleVisibility = separate ? .visible : .hidden
        window.isRestorable = false; window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 760, height: 440)
        if !separate { window.setFrameAutosaveName("ClaudeWorkspace.Main") }
        if window.frame.origin == .zero { window.center() }
        window.delegate = self
        panelTabs.selectedSegmentBezelColor = .controlAccentColor
        panelTabs.target = self
        panelTabs.action = #selector(panelTabChanged)
        panelTabs.setAccessibilityLabel("Workspace view")
        var controls: [NSView] = [panelTabs]
        if !separate {
            let toggle = button("", "sidebar.left", target: self, action: #selector(toggleProjects))
            toggle.setButtonType(.toggle)
            toggle.toolTip = "Show or hide Projects"
            toggle.setAccessibilityLabel("Show or hide Projects")
            sidebarButton = toggle
            controls.insert(toggle, at: 0)
        } else {
            branchLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 150).isActive = true
            controls.insert(branchLabel, at: 0)
        }
        toolbarDelegate = ToolbarItems(controls: stack(controls, gap: 5))
        let toolbar = NSToolbar(identifier: "WorkspaceToolbar"); toolbar.delegate = toolbarDelegate
        toolbar.displayMode = .iconOnly; window.toolbar = toolbar; window.toolbarStyle = .unifiedCompact

        let root = NSView(); window.contentView = root
        body.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(body)
        NSLayoutConstraint.activate([body.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor),
            body.bottomAnchor.constraint(equalTo: root.bottomAnchor), body.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            body.trailingAnchor.constraint(equalTo: root.trailingAnchor)])
        let main = NSView()
        pin(stage, in: main); pin(inspector, in: main)
        main.translatesAutoresizingMaskIntoConstraints = false
        body.addSubview(main)
        let fullWidth = main.leadingAnchor.constraint(equalTo: body.leadingAnchor)
        mainLeading = fullWidth
        NSLayoutConstraint.activate([
            main.topAnchor.constraint(equalTo: body.topAnchor),
            main.bottomAnchor.constraint(equalTo: body.bottomAnchor),
            main.trailingAnchor.constraint(equalTo: body.trailingAnchor)
        ])
        if separate {
            fullWidth.isActive = true
        } else {
            let sidebar = makeSidebar()
            self.sidebar = sidebar
            sidebar.translatesAutoresizingMaskIntoConstraints = false
            body.addSubview(sidebar)
            NSLayoutConstraint.activate([
                sidebar.topAnchor.constraint(equalTo: body.topAnchor),
                sidebar.bottomAnchor.constraint(equalTo: body.bottomAnchor),
                sidebar.leadingAnchor.constraint(equalTo: body.leadingAnchor)
            ])
            sidebarLeading = main.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: 1)
            setProjectsHidden(UserDefaults.standard.bool(forKey: "projectsHidden"))
        }
        stage.wantsLayer = true; stage.layer?.backgroundColor = graphite.cgColor
        terminalPage = NSView()
        pin(terminalPage, in: stage)
        welcome = makeWelcome(); pin(welcome, in: stage)
        pin(diff.content, in: inspector); pin(files.content, in: inspector)
        diff.refresh = { [weak self] in self?.scheduleRefresh(immediate: true) }
        files.select = { [weak self] path in self?.openFile(path) }
        files.dirty = { [weak self] path in self?.current?.drafts[path]?.dirty == true }
        if let data = UserDefaults.standard.data(forKey: "worktrees"),
           let records = try? JSONDecoder().decode([Preferences].self, from: data) { saved = records }
        refreshSidebar(); redraw()
    }

    func present(restore: Bool = true) {
        window.makeKeyAndOrderFront(nil)
        if restore, current == nil, let last = UserDefaults.standard.string(forKey: "activeWorktree"),
           saved.contains(where: { $0.path == last }), FileManager.default.fileExists(atPath: last) {
            open(URL(fileURLWithPath: last))
        }
    }
    private func makeWelcome() -> NSView {
        let background = NSView()
        let symbol = NSImageView(image: NSImage(systemSymbolName: "terminal", accessibilityDescription: nil)!)
        symbol.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 44, weight: .light)
        symbol.contentTintColor = accent
        let title = label("Hiterminal", size: 32, weight: .semibold, color: .white)
        let subtitle = label("Open a Git worktree to start Claude Code.", size: 15, color: .lightGray)
        let open = button("Open Project…", "folder", target: self, action: #selector(openPanel))
        open.controlSize = .large
        let column = stack([symbol, title, subtitle, open], .vertical, gap: 12)
        column.setCustomSpacing(23, after: subtitle); column.alignment = .centerX
        column.translatesAutoresizingMaskIntoConstraints = false; background.addSubview(column)
        NSLayoutConstraint.activate([column.centerXAnchor.constraint(equalTo: background.centerXAnchor),
                                     column.centerYAnchor.constraint(equalTo: background.centerYAnchor, constant: -18)])
        return background
    }

    @objc func openPanel() { chooseProject(inNewWindow: separate) }
    @objc func openNewWindowPanel() { chooseProject(inNewWindow: true) }

    private func chooseProject(inNewWindow: Bool) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.allowsMultipleSelection = false
        panel.prompt = "Open Project"; panel.message = "Choose a Git repository or worktree."
        panel.beginSheetModal(for: window) { [weak self] answer in
            guard let self, answer == .OK, let path = panel.url else { return }
            if inNewWindow { self.openInNewWindow?(path) }
            else { self.open(path) }
        }
    }

    func open(_ folder: URL) {
        do {
            open(try GitRepository(folder: folder))
        } catch {
            let alert = NSAlert(); alert.messageText = "Could not open this project"
            alert.informativeText = error.localizedDescription; alert.beginSheetModal(for: window)
            refreshSidebar()
        }
    }

    func open(_ repo: GitRepository, startWithClaude: Bool = true) {
        let path = repo.root.path
        if states[path] == nil {
            let prefs = saved.first { $0.path == path } ?? Preferences(path: path)
            let state = Worktree(repo, prefs); states[path] = state
        }
        current = states[path]
        guard let state = current else { return }
        if !saved.contains(where: { $0.path == path }) { saved.append(state.prefs) }
        if state.deck == nil {
            // A separate window does not save its tabs, so it starts fresh instead of resuming the main window's chats.
            let restore = separate ? [] : (state.prefs.claudeTabs ?? []).filter { ClaudeHistory.isSessionID($0.session) }
            let deck = TerminalDeck(root: repo.root, startWithClaude: startWithClaude, restore: restore)
            state.deck = deck; pin(deck.content, in: terminalPage)
            state.prefs.claudeTabs = deck.savedClaudeTabs()
            deck.onChange = { [weak self, weak state, weak deck] in
                guard let self, let state, let deck else { return }
                state.prefs.claudeTabs = deck.savedClaudeTabs()
                self.persist()
            }
        }
        for other in states.values { other.deck?.content.isHidden = other !== state }
        watcher = ChangeWatch(paths: repo.watchPaths) { [weak self] in self?.scheduleRefresh() }
        window.title = "\(repo.root.lastPathComponent) — Hiterminal"
        window.representedURL = repo.root
        refreshSidebar(); redraw(); persist(); scheduleRefresh(immediate: true)
        visibleDeck?.focus()
    }

    func runTerminalCommand(_ command: String, title: String?, in repo: GitRepository) -> TerminalRecord? {
        if current?.repo.root != repo.root { open(repo, startWithClaude: false) }
        showPanel(.terminal)
        present(restore: false)
        return current?.deck?.runCommand(command, title: title)
    }

    func commandRecords(at root: URL, id: UUID? = nil, tailLines: Int? = nil) -> [TerminalRecord] {
        states[root.path]?.deck?.commandRecords(id: id, tailLines: tailLines) ?? []
    }

    func rememberProject(_ url: URL) {
        guard !saved.contains(where: { $0.path == url.path }) else { return }
        saved.append(Preferences(path: url.path))
        persist(); refreshSidebar()
    }

    private func persist() {
        guard !separate else { return }
        for state in states.values {
            if let index = saved.firstIndex(where: { $0.path == state.repo.root.path }) { saved[index] = state.prefs }
        }
        if let data = try? JSONEncoder().encode(saved) { UserDefaults.standard.set(data, forKey: "worktrees") }
        UserDefaults.standard.set(current?.repo.root.path, forKey: "activeWorktree")
    }

    @objc func toggleProjects() {
        guard let sidebar else { return }
        let hidden = !sidebar.isHidden
        setProjectsHidden(hidden)
        UserDefaults.standard.set(hidden, forKey: "projectsHidden")
    }

    private func setProjectsHidden(_ hidden: Bool) {
        if hidden {
            sidebarLeading?.isActive = false
            mainLeading?.isActive = true
        } else {
            mainLeading?.isActive = false
            sidebarLeading?.isActive = true
        }
        sidebar?.isHidden = hidden
        sidebarButton?.state = hidden ? .off : .on
    }

    private func makeSidebar() -> NSView {
        let heading = label("Projects", size: 13, weight: .semibold)
        let open = button("", "plus", target: self, action: #selector(openPanel))
        open.setAccessibilityLabel("Open Project")
        open.toolTip = "Open Project…"
        let header = padded(stack([heading, spacer(), open], gap: 4), x: 10, y: 8)

        let column = NSTableColumn(identifier: .init("worktree"))
        column.resizingMask = .autoresizingMask
        projects.addTableColumn(column)
        projects.headerView = nil
        projects.style = .sourceList
        projects.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        projects.rowHeight = 28
        projects.dataSource = self
        projects.delegate = self
        let projectMenu = NSMenu()
        let openWindow = NSMenuItem(title: "Open in New Window", action: #selector(openSelectedInNewWindow), keyEquivalent: "")
        openWindow.target = self
        projectMenu.addItem(openWindow)
        projectMenu.addItem(.separator())
        let remove = NSMenuItem(title: "Remove from Projects", action: #selector(removeSelectedProject), keyEquivalent: "")
        remove.target = self
        projectMenu.addItem(remove)
        projects.menu = projectMenu
        projects.setAccessibilityLabel("Projects and worktrees")

        let scroll = NSScrollView()
        scroll.documentView = projects
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        projects.backgroundColor = .clear
        let sidebar = NSView()
        sidebar.wantsLayer = true
        sidebar.layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
        sidebar.widthAnchor.constraint(equalToConstant: 190).isActive = true
        pin(vertical([header, scroll, rule(), padded(branchLabel, x: 12, y: 8)]), in: sidebar)
        return sidebar
    }

    private var contextProjectRow: Int? {
        let row = projects.clickedRow >= 0 ? projects.clickedRow : projects.selectedRow
        return saved.indices.contains(row) ? row : nil
    }

    @objc private func openSelectedInNewWindow() {
        guard let row = contextProjectRow else { return }
        openInNewWindow?(URL(fileURLWithPath: saved[row].path))
    }

    @objc private func removeSelectedProject() {
        guard let row = contextProjectRow else { return }
        let removed = saved.remove(at: row)
        if removed.path == current?.repo.root.path {
            current?.deck?.content.isHidden = true
            current = nil
            if !saved.isEmpty {
                let next = saved[min(row, saved.count - 1)]
                if let repo = states[next.path]?.repo ?? (try? GitRepository(folder: URL(fileURLWithPath: next.path))) {
                    open(repo)
                    return
                }
            }
            watcher = nil
            pending?.cancel()
            request += 1
            window.title = "Hiterminal"
            window.representedURL = nil
            redraw()
        }
        persist()
        refreshSidebar()
    }

    private func refreshSidebar() {
        guard !separate else { return }
        refreshingProjects = true
        defer { refreshingProjects = false }
        projects.reloadData()
        if let path = current?.repo.root.path, let row = saved.firstIndex(where: { $0.path == path }) {
            projects.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            projects.scrollRowToVisible(row)
        } else {
            projects.deselectAll(nil)
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { saved.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let path = saved[row].path
        let name = URL(fileURLWithPath: path).lastPathComponent
        let duplicate = saved.contains {
            $0.path != path && URL(fileURLWithPath: $0.path).lastPathComponent == name
        }
        let title = duplicate ? (path as NSString).abbreviatingWithTildeInPath : name
        let text = label(title, size: 13)
        let icon = NSImageView(image: NSImage(systemSymbolName: "folder", accessibilityDescription: nil)!)
        icon.contentTintColor = .secondaryLabelColor
        icon.widthAnchor.constraint(equalToConstant: 16).isActive = true
        let rowView = padded(stack([icon, text, spacer()], gap: 6), x: 7, y: 3)
        rowView.toolTip = path
        return rowView
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        let row = projects.selectedRow
        guard !refreshingProjects, saved.indices.contains(row), saved[row].path != current?.repo.root.path else { return }
        open(URL(fileURLWithPath: saved[row].path))
    }

    @objc func toggleDiff() { toggle(.diff) }
    @objc func toggleFiles() { toggle(.files) }
    @objc private func panelTabChanged() {
        let index = panelTabs.selectedSegment
        guard Panel.allCases.indices.contains(index) else { return }
        showPanel(Panel.allCases[index])
    }

    private func toggle(_ panel: Panel) {
        showPanel(current?.prefs.panel == panel ? .terminal : panel)
    }

    private func showPanel(_ panel: Panel) {
        guard let state = current, state.prefs.panel != panel else { return }
        state.prefs.panel = panel
        redraw(); persist(); scheduleRefresh(immediate: true)
        visibleDeck?.focus()
    }
    private func redraw() {
        let panel = current?.prefs.panel ?? .terminal
        welcome.isHidden = current != nil; terminalPage.isHidden = current == nil
        if panel != .terminal, let responder = window.firstResponder as? NSView, responder.isDescendant(of: stage) {
            window.makeFirstResponder(nil)
        }
        stage.isHidden = panel != .terminal
        inspector.isHidden = panel == .terminal
        diff.content.isHidden = panel != .diff; files.content.isHidden = panel != .files
        panelTabs.selectedSegment = Panel.allCases.firstIndex(of: panel) ?? 0
        panelTabs.setEnabled(current != nil, forSegment: 1)
        panelTabs.setEnabled(current != nil, forSegment: 2)
        branchLabel.stringValue = current?.branch ?? ""
        if panel == .files { loadFile() }
        if panel == .diff { diff.display([], message: "Reading Git changes…", force: true) }
        else { diff.display([], message: "", force: true) }
    }
    func openFile(_ path: String?) {
        guard let state = current else { return }
        state.prefs.filePath = path; state.prefs.env = nil
        state.drafts = state.drafts.filter { $0.value.dirty || $0.key == path }
        loadFile(); persist()
    }
    private func loadFile() {
        guard let state = current else { return }
        files.showRoot(state.repo.root)
        guard let path = state.prefs.filePath ?? state.prefs.env else { files.show(nil, path: nil); return }
        do {
            if state.drafts[path] == nil { state.drafts[path] = try FileDraft(folder: state.repo.root, path: path) }
            files.show(state.drafts[path], path: path); files.editor.checkDisk()
        } catch { files.show(nil, path: path, error: error.localizedDescription) }
    }
    @objc func saveFile() { if current?.prefs.panel == .files { files.editor.save() } }
    private var visibleDeck: TerminalDeck? {
        guard current?.prefs.panel == .terminal else { return nil }
        return current?.deck
    }
    @objc func newClaude() { visibleDeck?.addClaude() }
    @objc func claudeHistory() { visibleDeck?.showHistory() }
    @objc func newShell() { visibleDeck?.addShell() }
    @objc func splitRight() { visibleDeck?.splitRight() }
    @objc func splitBelow() { visibleDeck?.splitBelow() }
    @objc func closePane() { visibleDeck?.closeActive() }
    @objc func previousTab() { visibleDeck?.cycle(-1) }
    @objc func nextTab() { visibleDeck?.cycle(1) }
    @objc func chromeInfo() {
        let alert = NSAlert(); alert.messageText = "Claude in Chrome"
        alert.informativeText = "Claude Code terminals start with --chrome. Type /chrome in its terminal to connect the official extension. Then ask Claude to open your local dev URL in Chrome."
        alert.beginSheetModal(for: window)
    }
    func windowDidBecomeKey(_ notification: Notification) { didBecomeKey?(); scheduleRefresh(immediate: true) }
    func scheduleRefresh(immediate: Bool = false) {
        request += 1; pending?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.readGit() }; pending = item
        DispatchQueue.main.asyncAfter(deadline: .now() + (immediate ? 0 : 0.25), execute: item)
    }
    private func readGit() {
        guard let state = current else { return }
        if state.prefs.panel == .files { files.onDiskChange() }
        guard !busy else { queued = true; return }
        busy = true
        let prefs = state.prefs, repo = state.repo, token = request
        gitQueue.async {
            let branch = repo.branch()
            let result = Result { prefs.panel == .diff ? try repo.workingChanges() : [] }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.busy = false
                if token == self.request && self.current === state {
                    state.branch = branch
                    self.branchLabel.stringValue = "⑂  " + branch
                    if prefs.panel == .diff {
                        switch result {
                        case .success(let patches):
                            let message = patches.isEmpty ? "No local changes"
                                : "\(patches.count) changed file\(patches.count == 1 ? "" : "s")"
                            self.diff.display(patches, message: message)
                        case .failure(let error): self.diff.display([], message: error.localizedDescription, force: true)
                        }
                    }
                }
                if self.queued { self.queued = false; self.readGit() }
            }
        }
    }
    func shutdown() {
        watcher = nil; pending?.cancel()
        for state in states.values { if let deck = state.deck { state.prefs.claudeTabs = deck.savedClaudeTabs() } }
        persist()
        states.values.forEach { $0.deck?.stop() }
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if !separate { closeMainWindow?(); return false }
        guard hasDirtyDrafts else { return true }
        let alert = NSAlert()
        alert.messageText = "Close with unsaved file changes?"
        alert.addButton(withTitle: "Keep Editing")
        alert.addButton(withTitle: "Discard and Close")
        return alert.runModal() == .alertSecondButtonReturn
    }
    func windowWillClose(_ notification: Notification) { shutdown(); didClose?() }
}

final class ToolbarItems: NSObject, NSToolbarDelegate {
    let controls: NSView
    init(controls: NSView) { self.controls = controls }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [.init("inspectors"), .flexibleSpace] }
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { toolbarAllowedItemIdentifiers(toolbar) }
    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: id)
        item.view = controls
        item.label = "Workspace"
        return item
    }
}
