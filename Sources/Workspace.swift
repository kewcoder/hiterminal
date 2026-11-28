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
    var activity = ClaudeActivity()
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
    var hasDirtyDrafts: Bool {
        states.values.contains { $0.drafts.values.contains { $0.dirty } } || separateWindows.values.contains { $0.hasDirtyDrafts }
    }

    /// A separate window shows one worktree, moved out of the main window, without Projects. The main window keeps the
    /// project list and every setting; a separate window hands its worktree's preferences to it.
    let separate: Bool
    private weak var mainWindow: Workspace?
    /// The main window's separate windows, by worktree path. A worktree lives in one window at a time.
    private(set) var separateWindows: [String: Workspace] = [:]
    /// Called with each new separate window, so the app can point its menu commands at it.
    var onSeparateWindow: ((Workspace) -> Void)?
    private var didClose: (() -> Void)?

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
        toggle.isHidden = separate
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
        setProjectsHidden(separate || UserDefaults.standard.bool(forKey: "projectsHidden"))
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
        saved = Self.savedProjects()
        guard !separate else { redraw(); return }
        removeOrphanedEnvironments()
        refreshSidebar(); redraw()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.trackActivity() }
        RunLoop.main.add(timer, forMode: .common)
    }

    private static func savedProjects() -> [Preferences] {
        guard let data = UserDefaults.standard.data(forKey: "worktrees"),
              let records = try? JSONDecoder().decode([Preferences].self, from: data) else { return [] }
        return records
    }

    // MARK: Separate windows

    /// The window that holds the worktree at `path`: a separate window, or this main window.
    func owner(of path: String) -> Workspace { separateWindows.values.first { $0.states[path] != nil } ?? self }
    var allWindows: [Workspace] { [self] + separateWindows.values }

    /// Moves the worktree, with its running terminals and processes, into a window of its own, or brings that window
    /// forward when it already has one.
    func openInNewWindow(_ path: String) {
        guard !separate else { return }
        if let existing = separateWindows[path] { existing.present(restore: false); return }
        guard let repo = states[path]?.repo ?? (try? GitRepository(folder: URL(fileURLWithPath: path))) else { return }
        let target = Workspace(separate: true)
        target.mainWindow = self
        separateWindows[path] = target
        onSeparateWindow?(target)
        target.didClose = { [weak self, weak target] in
            guard let self, let target else { return }
            self.separateWindows.removeValue(forKey: path)
            if let state = target.release(path) { self.adopt(state) } else { self.refreshSidebar() }
        }
        if let state = release(path) { target.adopt(state) } else { target.open(repo) }
        target.window.setFrame(window.frame, display: false)
        target.window.setFrameTopLeftPoint(target.window.cascadeTopLeft(from: NSPoint(x: window.frame.minX, y: window.frame.maxY)))
        target.present(restore: false)
        refreshSidebar()
    }

    /// Takes the worktree out of this window, keeping its terminals and processes running, and shows another one.
    private func release(_ path: String) -> Worktree? {
        guard let state = states.removeValue(forKey: path) else { return nil }
        if let deck = state.deck { state.prefs.claudeTabs = deck.savedClaudeTabs() }
        state.deck?.content.removeFromSuperview()
        absorb(state.prefs)
        if state === current {
            if separate { current = nil } else { leaveCurrent(near: rows.firstIndex { saved[$0.index].path == path } ?? 0) }
        }
        updateDockBadge()
        return state
    }

    /// Puts a worktree from another window into this one. The main window keeps it in the background; a separate
    /// window shows it.
    private func adopt(_ state: Worktree) {
        let path = state.repo.root.path
        states[path] = state
        if let index = saved.firstIndex(where: { $0.path == path }) { saved[index] = state.prefs } else { saved.append(state.prefs) }
        if let deck = state.deck {
            pin(deck.content, in: terminalPage)
            deck.content.isHidden = true
        }
        wireDeck(of: state)
        wireSupervisor(of: state)
        if separate || current == nil { open(state.repo) } else { persist(); refreshSidebar() }
    }

    /// Records a worktree's preferences from a separate window in the main window's project list.
    private func absorb(_ prefs: Preferences) {
        guard !separate else { mainWindow?.absorb(prefs); return }
        guard let index = saved.firstIndex(where: { $0.path == prefs.path }) else { return }
        saved[index] = prefs
        if let data = try? JSONEncoder().encode(saved) { UserDefaults.standard.set(data, forKey: "worktrees") }
    }

    /// After the shown worktree leaves this window: shows the nearest worktree still here, or the welcome view.
    private func leaveCurrent(near row: Int) {
        current?.deck?.content.isHidden = true
        current = nil
        rows = ProjectTree.rows(saved.map(\.path), main: ProjectTree.mainCheckout)
        let here = rows.indices.filter {
            let path = saved[rows[$0].index].path
            return separateWindows[path] == nil && (states[path] != nil || FileManager.default.fileExists(atPath: path))
        }
        if let next = here.min(by: { abs($0 - row) < abs($1 - row) }) {
            let path = saved[rows[next].index].path
            if let repo = states[path]?.repo ?? (try? GitRepository(folder: URL(fileURLWithPath: path))) { open(repo); return }
        }
        watcher = nil
        pending?.cancel()
        request += 1
        window.title = "Hiterminal"
        window.representedURL = nil
        redraw()
        refreshSidebar()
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
        if let mainWindow { mainWindow.present(restore: false); mainWindow.openPanel(); return }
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

    /// The worktree's state and terminals, kept in Projects. Terminals created here stay hidden until it is opened.
    @discardableResult
    private func prepare(_ repo: GitRepository, startWithClaude: Bool) -> Worktree {
        let path = repo.root.path
        let state = states[path] ?? Worktree(repo, saved.first { $0.path == path } ?? Preferences(path: path))
        states[path] = state
        if !saved.contains(where: { $0.path == path }) { saved.append(state.prefs) }
        if state.deck == nil {
            let restore = (state.prefs.claudeTabs ?? []).filter { ClaudeHistory.isSessionID($0.session) }
            let deck = TerminalDeck(root: repo.root, startWithClaude: startWithClaude, restore: restore)
            state.deck = deck; pin(deck.content, in: terminalPage)
            deck.content.isHidden = state !== current
            state.prefs.claudeTabs = deck.savedClaudeTabs()
            wireDeck(of: state)
        }
        return state
    }

    private func wireDeck(of state: Worktree) {
        state.deck?.onChange = { [weak self, weak state] in
            guard let self, let state, let deck = state.deck else { return }
            state.prefs.claudeTabs = deck.savedClaudeTabs()
            self.persist()
        }
    }

    func open(_ repo: GitRepository, startWithClaude: Bool = true) {
        if let other = separateWindows[repo.root.path] { other.present(restore: false); refreshSidebar(); return }
        if separate, let current, current.repo.root != repo.root, let mainWindow {
            mainWindow.open(repo, startWithClaude: startWithClaude); mainWindow.present(restore: false); return
        }
        current?.lastActive = Date()
        let state = prepare(repo, startWithClaude: startWithClaude)
        current = state
        state.lastActive = Date()
        state.activity.seen()
        updateDockBadge()
        for other in states.values { other.deck?.content.isHidden = other !== state }
        watcher = ChangeWatch(paths: repo.watchPaths) { [weak self] in self?.scheduleRefresh() }
        window.title = "\(repo.root.lastPathComponent) — Hiterminal"
        window.representedURL = repo.root
        refreshSidebar(); redraw(); persist(); scheduleRefresh(immediate: true)
        visibleDeck?.focus()
        if state.prefs.environment != nil { startProcesses(for: state) }
    }

    /// A command from Claude Code over MCP. It opens in the worktree's own terminals without switching the window to
    /// that worktree, so a Claude Code session in one worktree never takes the screen from another.
    func runTerminalCommand(_ command: String, title: String?, in repo: GitRepository) -> TerminalRecord? {
        if let other = separateWindows[repo.root.path] { return other.runTerminalCommand(command, title: title, in: repo) }
        guard current != nil else {
            open(repo, startWithClaude: false)
            showPanel(.terminal)
            return current?.deck?.runCommand(command, title: title)
        }
        let known = saved.contains { $0.path == repo.root.path }
        let state = prepare(repo, startWithClaude: false)
        if state === current { showPanel(.terminal) }
        if !known { persist(); refreshSidebar() }
        return state.deck?.runCommand(command, title: title)
    }

    /// Claude Code used this worktree's tools: it counts as activity, and processes stopped for idle time start again.
    func touch(_ root: URL) {
        if let other = separateWindows[root.path] { other.touch(root); return }
        guard let state = states[root.path] else { return }
        state.lastActive = Date()
        if state.supervisor?.processes.contains(where: { $0.idle }) == true { startProcesses(for: state) }
    }

    /// Updates each worktree's Claude activity once a second, and the sidebar rows and Dock badge that show it.
    private func trackActivity() {
        let now = Date()
        var changed = IndexSet()
        for (path, state) in states {
            guard let deck = state.deck else { continue }
            let watched = state === current && window.isVisible
            let shown = state.activity.update(lastOutput: deck.lastClaudeOutput, now: now, watched: watched)
            if state.activity.working { state.lastActive = now }
            if shown, let row = rows.firstIndex(where: { saved[$0.index].path == path }) { changed.insert(row) }
        }
        guard !changed.isEmpty else { return }
        projects.reloadData(forRowIndexes: changed, columnIndexes: IndexSet(integer: 0))
        updateDockBadge()
    }

    private func updateDockBadge() {
        guard !separate else { return }
        let waiting = states.values.filter { $0.activity.attention }.count
        NSApp.dockTile.badgeLabel = waiting > 0 ? String(waiting) : nil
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
        if separate { states.values.forEach { absorb($0.prefs) }; return }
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
        let newWindow = NSMenuItem(title: "Open in New Window", action: #selector(openSelectedInNewWindow), keyEquivalent: "")
        newWindow.target = self
        projectMenu.addItem(newWindow)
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

    @objc private func openSelectedInNewWindow() {
        guard let row = contextProjectRow else { return }
        openInNewWindow(saved[rows[row].index].path)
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
                    let target = self.mainWindow ?? self
                    target.open(folder)
                    target.present(restore: false)
                    if ready { target.setUpEnvironment() }
                    completion?(folder)
                case .failure(let error):
                    let alert = NSAlert(); alert.messageText = "Could not create the workspace"
                    alert.informativeText = error.localizedDescription; alert.beginSheetModal(for: self.window)
                    completion?(nil)
                }
            }
        }
    }

    /// Remove from Projects takes everything Hiterminal runs for the worktree with it: its terminals close, and an
    /// environment is torn down (processes stop, Yerd sites and proxies are unlinked), since nothing would be left to
    /// do it later. It asks first when that stops something. The folder, its branch and its Claude Code chats stay.
    @objc private func removeSelectedProject() {
        guard let row = contextProjectRow else { return }
        let path = saved[rows[row].index].path
        separateWindows[path]?.window.close()
        let record = states[path]?.prefs.environment ?? saved[rows[row].index].environment
        let claudeTabs = states[path]?.deck?.openClaudeTabs ?? 0
        var effects: [String] = []
        if claudeTabs > 0 { effects.append(claudeTabs == 1 ? "closes its Claude Code tab" : "closes its \(claudeTabs) Claude Code tabs") }
        if states[path]?.drafts.values.contains(where: { $0.dirty }) == true { effects.append("discards its unsaved file changes") }
        if let record {
            effects.append("stops its processes and unlinks \((record.sites + record.proxies).joined(separator: ", ")) from Yerd")
        }
        guard !effects.isEmpty else { removeProject(path); return }
        let alert = NSAlert()
        alert.messageText = "Remove \(URL(fileURLWithPath: path).lastPathComponent) from Projects?"
        alert.informativeText = "This " + effects.joined(separator: ", ") + ". The folder, its branch and its Claude Code chats stay."
        alert.addButton(withTitle: "Cancel"); alert.addButton(withTitle: "Remove")
        alert.beginSheetModal(for: window) { [weak self] answer in
            guard let self, answer == .alertSecondButtonReturn else { return }
            if let record { self.tearDown(record, root: URL(fileURLWithPath: path, isDirectory: true), state: self.states[path]) }
            self.removeProject(path)
        }
    }

    private func removeProject(_ path: String) {
        guard let index = saved.firstIndex(where: { $0.path == path }) else { return }
        let row = rows.firstIndex { $0.index == index } ?? 0
        let removed = saved.remove(at: index)
        if let state = states.removeValue(forKey: path) {
            stopProcesses(for: state)
            state.deck?.stop(); state.deck?.content.removeFromSuperview(); state.deck = nil
        }
        updateDockBadge()
        persist()
        if removed.path == current?.repo.root.path { leaveCurrent(near: row) } else { refreshSidebar() }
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
        var views: [NSView] = (nested ? [indent] : []) + [icon, text, spacer()]
        let activity = states[path]?.activity
        if separateWindows[path] != nil {
            let mark = NSImageView(image: NSImage(systemSymbolName: "macwindow", accessibilityDescription: "Open in its own window")!)
            mark.contentTintColor = .secondaryLabelColor
            views.append(mark)
        } else if activity?.working == true {
            let spinner = NSProgressIndicator()
            spinner.style = .spinning; spinner.controlSize = .small; spinner.isDisplayedWhenStopped = false
            spinner.widthAnchor.constraint(equalToConstant: 12).isActive = true
            spinner.heightAnchor.constraint(equalToConstant: 12).isActive = true
            spinner.setAccessibilityLabel("Claude Code is working")
            spinner.startAnimation(nil)
            views.append(spinner)
        } else if activity?.attention == true {
            let dot = NSImageView(image: NSImage(systemSymbolName: "circle.fill", accessibilityDescription: "Claude Code is done or needs you")!)
            dot.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 7, weight: .regular)
            dot.contentTintColor = .controlAccentColor
            views.append(dot)
        }
        let rowView = padded(stack(views, gap: 6), x: 7, y: 3)
        rowView.toolTip = separateWindows[path] != nil ? path + "\nOpen in its own window"
            : activity?.working == true ? path + "\nClaude Code is working"
            : activity?.attention == true ? path + "\nClaude Code is done or needs you" : path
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
        let known = separate ? Self.savedProjects() : saved
        let taken = Set((known.compactMap(\.environment) + states.values.compactMap(\.prefs.environment))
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
        separateWindows.values.forEach { $0.shutdown() }
        watcher = nil; pending?.cancel()
        for state in states.values { if let deck = state.deck { state.prefs.claudeTabs = deck.savedClaudeTabs() } }
        persist()
        states.values.forEach { $0.supervisor?.stopAll(); $0.deck?.stop() }
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if separate { return true }
        closeMainWindow?(); return false
    }
    /// A separate window gives its worktree back to the main window, where its terminals keep running.
    func windowWillClose(_ notification: Notification) {
        guard separate, let didClose else { return }
        self.didClose = nil
        didClose()
    }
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
