import AppKit

enum Panel: String, Codable, CaseIterable { case terminal, diff, files, sites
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
    var environment: EnvironmentRecord? // What Hiterminal set up for this worktree, for teardown.
}

final class Worktree {
    let repo: GitRepository
    var prefs: Preferences
    var deck: TerminalDeck?
    var drafts: [String: FileDraft] = [:]
    var branch = ""
    var supervisor: ProcessSupervisor?
    var lastActive = Date()
    init(_ repo: GitRepository, _ prefs: Preferences) { self.repo = repo; self.prefs = prefs }
}

final class Workspace: NSObject, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1060, height: 710),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                          backing: .buffered, defer: false)
    var states: [String: Worktree] = [:]
    private var saved: [Preferences] = []
    var current: Worktree?
    private var watcher: ChangeWatch?
    private let gitQueue = DispatchQueue(label: "Hiterminal.git", qos: .userInitiated)
    private var pending: DispatchWorkItem?, request = 0
    private var busy = false, queued = false
    private let projects = NSTableView()
    private var rows: [ProjectTree.Row] = [] // The sidebar's rows, each pointing into `saved`.
    private var refreshingProjects = false
    private var sidebar: NSView?
    private var sidebarButton: NSButton?
    private var mainLeading: NSLayoutConstraint?
    private var sidebarLeading: NSLayoutConstraint?
    var didBecomeKey: (() -> Void)?
    var closeMainWindow: (() -> Void)?
    var onUpdate: (() -> Void)?
    private var updateButton: NSButton?
    private let branchLabel = label("", size: 12, color: .secondaryLabelColor, mono: true)
    private let body = NSView(), stage = NSView(), inspector = NSView()
    private let diff = DiffPane(), files = FileBrowser(), sites = SitesPanel()
    private let environmentQueue = DispatchQueue(label: "Hiterminal.environment", qos: .userInitiated)
    private var sitesRequest = 0
    private let panelTabs = NSSegmentedControl(labels: ["CLI", "Diff", "Files", "Sites"],
                                                trackingMode: .selectOne, target: nil, action: nil)
    private var welcome: NSView!, terminalPage: NSView!
    private var toolbarDelegate: ToolbarItems!
    var hasDirtyDrafts: Bool { states.values.contains { $0.drafts.values.contains { $0.dirty } } }

    override init() {
        super.init()
        window.title = "Hiterminal"; window.titleVisibility = .hidden
        window.isRestorable = false; window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 760, height: 440)
        window.setFrameAutosaveName("ClaudeWorkspace.Main")
        if window.frame.origin == .zero { window.center() }
        window.delegate = self
        panelTabs.selectedSegmentBezelColor = .controlAccentColor
        panelTabs.target = self
        panelTabs.action = #selector(panelTabChanged)
        panelTabs.setAccessibilityLabel("Workspace view")
        let toggle = button("", "sidebar.left", target: self, action: #selector(toggleProjects))
        toggle.setButtonType(.toggle)
        toggle.toolTip = "Show or hide Projects"
        toggle.setAccessibilityLabel("Show or hide Projects")
        sidebarButton = toggle
        let update = button("Update", "arrow.down.circle", target: self, action: #selector(updateClicked))
        update.isHidden = true
        update.contentTintColor = .controlAccentColor
        update.setAccessibilityLabel("Update Hiterminal")
        updateButton = update
        let controls: [NSView] = [toggle, panelTabs, update]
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
        stage.wantsLayer = true; stage.layer?.backgroundColor = graphite.cgColor
        terminalPage = NSView()
        pin(terminalPage, in: stage)
        welcome = makeWelcome(); pin(welcome, in: stage)
        pin(diff.content, in: inspector); pin(files.content, in: inspector); pin(sites.content, in: inspector)
        sites.refresh = { [weak self] in self?.refreshSites() }
        sites.setUp = { [weak self] in self?.setUpEnvironment() }
        sites.remove = { [weak self] in self?.confirmRemoveEnvironment() }
        sites.processAction = { [weak self] name, action in self?.processAction(name, action) }
        diff.refresh = { [weak self] in self?.scheduleRefresh(immediate: true) }
        files.select = { [weak self] path in self?.openFile(path) }
        files.dirty = { [weak self] path in self?.current?.drafts[path]?.dirty == true }
        if let data = UserDefaults.standard.data(forKey: "worktrees"),
           let records = try? JSONDecoder().decode([Preferences].self, from: data) { saved = records }
        removeOrphanedEnvironments()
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

    @objc func openPanel() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.allowsMultipleSelection = false
        panel.prompt = "Open Project"; panel.message = "Choose a Git repository or worktree."
        panel.beginSheetModal(for: window) { [weak self] answer in
            guard let self, answer == .OK, let path = panel.url else { return }
            self.open(path)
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
        current?.lastActive = Date()
        current = states[path]
        guard let state = current else { return }
        state.lastActive = Date()
        if !saved.contains(where: { $0.path == path }) { saved.append(state.prefs) }
        if state.deck == nil {
            let restore = (state.prefs.claudeTabs ?? []).filter { ClaudeHistory.isSessionID($0.session) }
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
        if state.prefs.environment != nil { startProcesses(for: state) }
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

    func persist() {
        for state in states.values {
            if let index = saved.firstIndex(where: { $0.path == state.repo.root.path }) { saved[index] = state.prefs }
        }
        if let data = try? JSONEncoder().encode(saved) { UserDefaults.standard.set(data, forKey: "worktrees") }
        UserDefaults.standard.set(current?.repo.root.path, forKey: "activeWorktree")
    }

    /// Shows or hides the toolbar's update button. A nil title hides it.
    func showUpdate(_ title: String?, detail: String = "") {
        updateButton?.isHidden = title == nil
        updateButton?.title = title ?? ""
        updateButton?.toolTip = detail
    }
    var updateTitle: String? { updateButton?.isHidden == false ? updateButton?.title : nil }
    @objc private func updateClicked() { onUpdate?() }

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
        let newWorkspace = NSMenuItem(title: "New Workspace…", action: #selector(newWorkspaceFromSelected), keyEquivalent: "")
        newWorkspace.target = self
        projectMenu.addItem(newWorkspace)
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
        return rows.indices.contains(row) ? row : nil
    }

    @objc private func newWorkspaceFromSelected() {
        guard let row = contextProjectRow else { return }
        askForWorkspace(from: URL(fileURLWithPath: saved[rows[row].index].path))
    }

    /// File > New Workspace: a new worktree of the current project.
    @objc func newWorkspace() {
        guard let root = current?.repo.root else { openPanel(); return }
        askForWorkspace(from: root)
    }

    private func askForWorkspace(from root: URL) {
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.placeholderString = "Fix refund rounding"
        field.setAccessibilityLabel("Task name")
        let alert = NSAlert()
        alert.messageText = "What is the task?"
        let branch = (try? GitRepository(folder: root))?.branch() ?? "the current branch"
        let main = WorktreePlan.mainCheckout(of: root)
        alert.informativeText = "Hiterminal creates a branch and worktree named after the task, from \(branch), in "
            + "\(main.lastPathComponent)-worktrees, then opens it with a Claude Code tab and its own environment."
        alert.accessoryView = field
        alert.addButton(withTitle: "Create"); alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { [weak self] answer in
            let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let self, answer == .alertFirstButtonReturn, !name.isEmpty else { return }
            self.createWorkspace(named: name, from: root)
        }
    }

    /// Creates the worktree off the main thread, opens it, then sets up its environment when Yerd and the main
    /// checkout's `.yerd.toml` files allow it.
    func createWorkspace(named name: String, from root: URL, completion: ((URL?) -> Void)? = nil) {
        environmentQueue.async { [weak self] in
            let result = Result { try NewWorkspace.create(from: root, name: name) }
            let ready: Bool
            if case .success(let folder) = result {
                let main = WorktreePlan.mainCheckout(of: folder)
                let plan = try? WorktreePlan.make(main: main, worktree: folder.lastPathComponent).available(in: folder)
                ready = plan?.isEmpty == false && YerdClient() != nil
            } else { ready = false }
            DispatchQueue.main.async {
                guard let self else { return }
                switch result {
                case .success(let folder):
                    self.open(folder)
                    if ready { self.setUpEnvironment() }
                    completion?(folder)
                case .failure(let error):
                    let alert = NSAlert(); alert.messageText = "Could not create the workspace"
                    alert.informativeText = error.localizedDescription; alert.beginSheetModal(for: self.window)
                    completion?(nil)
                }
            }
        }
    }

    /// Remove from Projects. A worktree with an environment also loses it: its processes stop and its Yerd sites and
    /// proxies are unlinked, since nothing would be left to tear them down later. The folder and branch stay.
    @objc private func removeSelectedProject() {
        guard let row = contextProjectRow else { return }
        let path = saved[rows[row].index].path
        guard let record = states[path]?.prefs.environment ?? saved[rows[row].index].environment else {
            removeProject(path); return
        }
        let alert = NSAlert()
        alert.messageText = "Remove \(URL(fileURLWithPath: path).lastPathComponent) from Projects?"
        alert.informativeText = "This also stops its processes and unlinks \((record.sites + record.proxies).joined(separator: ", "))"
            + " from Yerd. The folder and its branch stay."
        alert.addButton(withTitle: "Cancel"); alert.addButton(withTitle: "Remove")
        alert.beginSheetModal(for: window) { [weak self] answer in
            guard let self, answer == .alertSecondButtonReturn else { return }
            self.tearDown(record, root: URL(fileURLWithPath: path, isDirectory: true), state: self.states[path])
            self.removeProject(path)
        }
    }

    private func removeProject(_ path: String) {
        guard let index = saved.firstIndex(where: { $0.path == path }) else { return }
        let row = rows.firstIndex { $0.index == index } ?? 0
        let removed = saved.remove(at: index)
        if removed.path == current?.repo.root.path {
            current?.deck?.content.isHidden = true
            current = nil
            rows = ProjectTree.rows(saved.map(\.path), main: ProjectTree.mainCheckout)
            if !rows.isEmpty {
                let next = saved[rows[min(row, rows.count - 1)].index]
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
        refreshingProjects = true
        defer { refreshingProjects = false }
        rows = ProjectTree.rows(saved.map(\.path), main: ProjectTree.mainCheckout)
        projects.reloadData()
        if let path = current?.repo.root.path, let row = rows.firstIndex(where: { saved[$0.index].path == path }) {
            projects.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            projects.scrollRowToVisible(row)
        } else {
            projects.deselectAll(nil)
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    /// A project row, or a worktree row indented under its project.
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let nested = rows[row].nested
        let path = saved[rows[row].index].path
        let name = URL(fileURLWithPath: path).lastPathComponent
        let duplicate = !nested && rows.contains {
            !$0.nested && saved[$0.index].path != path && URL(fileURLWithPath: saved[$0.index].path).lastPathComponent == name
        }
        let title = duplicate ? (path as NSString).abbreviatingWithTildeInPath : name
        let text = label(title, size: 13)
        text.lineBreakMode = .byTruncatingMiddle
        let icon = NSImageView(image: NSImage(systemSymbolName: nested ? "arrow.triangle.branch" : "folder",
                                              accessibilityDescription: nil)!)
        icon.contentTintColor = .secondaryLabelColor
        icon.widthAnchor.constraint(equalToConstant: 16).isActive = true
        let indent = NSView()
        indent.widthAnchor.constraint(equalToConstant: 10).isActive = true
        let rowView = padded(stack((nested ? [indent] : []) + [icon, text, spacer()], gap: 6), x: 7, y: 3)
        rowView.toolTip = path
        return rowView
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        let row = projects.selectedRow
        guard !refreshingProjects, rows.indices.contains(row) else { return }
        let path = saved[rows[row].index].path
        guard path != current?.repo.root.path else { return }
        open(URL(fileURLWithPath: path))
    }

    @objc func toggleDiff() { toggle(.diff) }
    @objc func toggleFiles() { toggle(.files) }
    @objc func toggleSites() { toggle(.sites) }
    @objc private func panelTabChanged() {
        let index = panelTabs.selectedSegment
        guard Panel.allCases.indices.contains(index) else { return }
        showPanel(Panel.allCases[index])
    }

    private func toggle(_ panel: Panel) {
        showPanel(current?.prefs.panel == panel ? .terminal : panel)
    }

    func showPanel(_ panel: Panel) {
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
        sites.content.isHidden = panel != .sites
        panelTabs.selectedSegment = Panel.allCases.firstIndex(of: panel) ?? 0
        for segment in 1..<Panel.allCases.count { panelTabs.setEnabled(current != nil, forSegment: segment) }
        if panel == .sites { refreshSites() }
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
    // MARK: Sites and worktree environments

    /// Reads Yerd and the worktree's config off the main thread, then shows them in the Sites view.
    func refreshSites() {
        guard let state = current else { return }
        sitesRequest += 1
        let token = sitesRequest, root = state.repo.root, record = state.prefs.environment
        let rows = processRows(for: state)
        environmentQueue.async { [weak self] in
            var model = SitesPanel.Model()
            model.record = record
            model.worktreeRoot = root.path
            model.processes = rows
            let main = WorktreePlan.mainCheckout(of: root)
            model.projectRoot = main.path
            model.isMainCheckout = main.standardizedFileURL.path == root.standardizedFileURL.path
            model.hasConfig = (try? WorktreePlan.make(main: main, worktree: root.lastPathComponent).available(in: root))?.isEmpty == false
            if let client = YerdClient() {
                do { model.snapshot = try client.snapshot() } catch { model.error = error.localizedDescription }
            } else { model.hasYerd = false }
            let upstreams = Set(model.snapshot?.sites.compactMap(\.upstream) ?? [])
            model.health = Self.probe(Array(upstreams))
            DispatchQueue.main.async {
                guard let self, token == self.sitesRequest, self.current === state else { return }
                self.sites.update(model)
            }
        }
    }

    func updateProcessRows(_ rows: [SitesPanel.ProcessRow]) { sites.updateProcesses(rows) }

    /// Any HTTP answer counts as up; a refused connection or a timeout counts as down.
    static func probe(_ urls: [String], timeout: TimeInterval = 1.5) -> [String: Bool] {
        final class Results: @unchecked Sendable { var values: [String: Bool] = [:]; let lock = NSLock() }
        let results = Results(), group = DispatchGroup()
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout; config.connectionProxyDictionary = [:]
        let session = URLSession(configuration: config)
        for value in urls {
            guard let url = URL(string: value) else { continue }
            group.enter()
            session.dataTask(with: url) { _, response, _ in
                results.lock.lock(); results.values[value] = response != nil; results.lock.unlock()
                group.leave()
            }.resume()
        }
        _ = group.wait(timeout: .now() + timeout + 1)
        session.invalidateAndCancel()
        results.lock.lock(); defer { results.lock.unlock() }
        return results.values
    }

    func setUpEnvironment() {
        guard let state = current else { return }
        let root = state.repo.root
        // Ports held by other worktrees stay theirs even while their processes are stopped.
        let taken = Set((saved.compactMap(\.environment) + states.values.compactMap(\.prefs.environment))
            .filter { $0.worktree != root.path }.flatMap { $0.ports.values })
        let previous = state.prefs.environment
        environmentQueue.async { [weak self] in
            let result = Result { () -> EnvironmentRecord in
                guard let client = YerdClient() else { throw WorkspaceError("Install Yerd from yerd.app first.") }
                let tld = (try? client.snapshot().tld) ?? "test"
                let main = WorktreePlan.mainCheckout(of: root)
                let plan = try WorktreePlan.make(main: main, worktree: root.lastPathComponent, tld: tld).available(in: root)
                var environment = WorktreeEnvironment(root: root, main: main, plan: plan, yerd: client)
                environment.tld = tld
                let missing = plan.processes.map(\.name).filter { previous?.ports[$0] == nil }
                let ports = (previous?.ports ?? [:]).merging(PortPool.allocate(missing, taken: taken)) { old, _ in old }
                return try environment.provision(ports: ports, previous: previous)
            }
            DispatchQueue.main.async {
                guard let self else { return }
                switch result {
                case .success(let record):
                    state.prefs.environment = record
                    self.persist()
                    self.stopProcesses(for: state)
                    self.startProcesses(for: state)
                case .failure(let error):
                    let alert = NSAlert(); alert.messageText = "Could not set up this worktree"
                    alert.informativeText = error.localizedDescription; alert.beginSheetModal(for: self.window)
                }
                self.refreshSites()
            }
        }
    }

    private func confirmRemoveEnvironment() {
        guard let state = current, let record = state.prefs.environment else { return }
        let alert = NSAlert()
        alert.messageText = "Remove this worktree's environment?"
        alert.informativeText = "This unlinks \((record.sites + record.proxies).joined(separator: ", ")) from Yerd and stops its processes."
            + " Files in the worktree stay as they are."
        alert.addButton(withTitle: "Keep"); alert.addButton(withTitle: "Remove")
        alert.beginSheetModal(for: window) { [weak self] answer in
            if answer == .alertSecondButtonReturn { self?.removeEnvironment(state) }
        }
    }

    private func removeEnvironment(_ state: Worktree) {
        guard let record = state.prefs.environment else { return }
        tearDown(record, root: state.repo.root, state: state)
    }

    /// Stops the worktree's processes and unlinks its Yerd sites and proxies. Files in the worktree stay as they are.
    private func tearDown(_ record: EnvironmentRecord, root: URL, state: Worktree?) {
        if let state { stopProcesses(for: state) }
        environmentQueue.async { [weak self] in
            var errors: [String] = []
            if let client = YerdClient() {
                let main = WorktreePlan.mainCheckout(of: root)
                let plan = (try? WorktreePlan.make(main: main, worktree: root.lastPathComponent))
                    ?? WorktreePlan(slug: record.slug, sites: [], processes: [], copy: [], clone: [], replacements: [:])
                errors = WorktreeEnvironment(root: root, main: main, plan: plan, yerd: client).teardown(record)
            }
            DispatchQueue.main.async {
                guard let self else { return }
                state?.prefs.environment = nil
                self.persist()
                if !errors.isEmpty { NSLog("Hiterminal environment teardown: %@", errors.joined(separator: "; ")) }
                self.refreshSites()
            }
        }
    }

    /// A worktree removed outside Hiterminal leaves Yerd sites pointing at a missing folder. Unlink them at launch.
    private func removeOrphanedEnvironments() {
        let orphans = saved.compactMap(\.environment).filter { !FileManager.default.fileExists(atPath: $0.worktree) }
        guard !orphans.isEmpty else { return }
        for index in saved.indices where saved[index].environment.map({ record in orphans.contains(record) }) == true {
            saved[index].environment = nil
        }
        if let data = try? JSONEncoder().encode(saved) { UserDefaults.standard.set(data, forKey: "worktrees") }
        environmentQueue.async {
            guard let client = YerdClient() else { return }
            for record in orphans {
                for name in record.sites { try? client.unlink(name) }
                for name in record.proxies { try? client.removeProxy(name) }
            }
        }
    }

    func shutdown() {
        watcher = nil; pending?.cancel()
        for state in states.values { if let deck = state.deck { state.prefs.claudeTabs = deck.savedClaudeTabs() } }
        persist()
        states.values.forEach { $0.supervisor?.stopAll(); $0.deck?.stop() }
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool { closeMainWindow?(); return false }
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
