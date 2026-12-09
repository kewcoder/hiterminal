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
    var taskOwner: String? // The worktree whose Claude Code session made this one for its task, in another repository.
    var tunnel: Bool? // Whether the worktree's sites are shared through the Cloudflare tunnel.
    var tunnelApex: Bool? // Whether its first Yerd site is served at the tunnel domain itself.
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
    /// The worktree's Yerd sites, as the tunnel would share them.
    var tunnelSites: [TunnelSite] = []
    init(_ repo: GitRepository, _ prefs: Preferences) { self.repo = repo; self.prefs = prefs }
}

final class Workspace: NSObject, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1060, height: 710),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                          backing: .buffered, defer: false)
    var states: [String: Worktree] = [:]
    private(set) var saved: [Preferences] = []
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
    private var sidebarWidth: NSLayoutConstraint?
    let notes = NotesPane()
    private var notesButton: NSButton?
    private var notesHandle: ResizeHandle?
    private var notesWidth: NSLayoutConstraint?
    private var mainToEdge: NSLayoutConstraint?, mainToNotes: NSLayoutConstraint?
    private static let notesWidths: ClosedRange<CGFloat> = 200...520
    private static let defaultNotesWidth: CGFloat = 260
    /// The main window, which keeps Projects for every window.
    var home: Workspace { mainWindow ?? self }
    /// Every worktree in Projects, with the current preferences of the open ones.
    var everyPreferences: [Preferences] {
        var entries = Dictionary(home.saved.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        for window in home.allWindows { for state in window.states.values { entries[state.repo.root.path] = state.prefs } }
        return Array(entries.values)
    }
    private var sidebarHandle: ResizeHandle?
    private static let sidebarWidths: ClosedRange<CGFloat> = 150...420
    private static let defaultSidebarWidth: CGFloat = 190
    var didBecomeKey: (() -> Void)?
    var closeMainWindow: (() -> Void)?
    var onUpdate: (() -> Void)?
    private var updateButton: NSButton?
    private let branchLabel = label("", size: 12, color: .secondaryLabelColor, mono: true)
    private let body = NSView(), stage = NSView(), inspector = NSView()
    private let diff = DiffPane(), files = FileBrowser()
    let sites = SitesPanel()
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
    private(set) weak var mainWindow: Workspace?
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
        let notesToggle = button("", "note.text", target: self, action: #selector(toggleNotes))
        notesToggle.setButtonType(.pushOnPushOff); notesToggle.toolTip = "Show or Hide Notes (⌥⌘N)"
        notesToggle.setAccessibilityLabel("Notes")
        notesButton = notesToggle
        toolbarDelegate = ToolbarItems(controls: stack(controls, gap: 5), trailing: notesToggle)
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
            main.bottomAnchor.constraint(equalTo: body.bottomAnchor)
        ])
        let notesView = notes.content
        notesView.translatesAutoresizingMaskIntoConstraints = false
        body.addSubview(notesView)
        let savedNotes = CGFloat(UserDefaults.standard.double(forKey: "notesWidth"))
        let notesWidth = notesView.widthAnchor.constraint(equalToConstant: savedNotes > 0
            ? min(Self.notesWidths.upperBound, max(Self.notesWidths.lowerBound, savedNotes)) : Self.defaultNotesWidth)
        self.notesWidth = notesWidth
        NSLayoutConstraint.activate([
            notesView.topAnchor.constraint(equalTo: body.topAnchor),
            notesView.bottomAnchor.constraint(equalTo: body.bottomAnchor),
            notesView.trailingAnchor.constraint(equalTo: body.trailingAnchor),
            notesWidth
        ])
        mainToEdge = main.trailingAnchor.constraint(equalTo: body.trailingAnchor)
        mainToNotes = main.trailingAnchor.constraint(equalTo: notesView.leadingAnchor, constant: -1)
        let notesHandle = makeNotesHandle()
        notesHandle.translatesAutoresizingMaskIntoConstraints = false
        body.addSubview(notesHandle)
        NSLayoutConstraint.activate([
            notesHandle.topAnchor.constraint(equalTo: body.topAnchor),
            notesHandle.bottomAnchor.constraint(equalTo: body.bottomAnchor),
            notesHandle.centerXAnchor.constraint(equalTo: notesView.leadingAnchor),
            notesHandle.widthAnchor.constraint(equalToConstant: 8)
        ])
        self.notesHandle = notesHandle
        setNotesHidden(!UserDefaults.standard.bool(forKey: "notesVisible"))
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
        let handle = makeSidebarHandle()
        handle.translatesAutoresizingMaskIntoConstraints = false
        body.addSubview(handle)
        NSLayoutConstraint.activate([
            handle.topAnchor.constraint(equalTo: body.topAnchor),
            handle.bottomAnchor.constraint(equalTo: body.bottomAnchor),
            handle.centerXAnchor.constraint(equalTo: sidebar.trailingAnchor),
            handle.widthAnchor.constraint(equalToConstant: 8)
        ])
        sidebarHandle = handle
        setProjectsHidden(separate || UserDefaults.standard.bool(forKey: "projectsHidden"))
        stage.wantsLayer = true; stage.layer?.backgroundColor = graphite.cgColor
        terminalPage = NSView()
        pin(terminalPage, in: stage)
        welcome = makeWelcome(); pin(welcome, in: stage)
        pin(diff.content, in: inspector); pin(files.content, in: inspector); pin(sites.content, in: inspector)
        sites.refresh = { [weak self] in self?.refreshSites() }
        sites.setUp = { [weak self] in self?.setUpEnvironment() }
        sites.remove = { [weak self] in self?.confirmRemoveEnvironment() }
        sites.removeSites = { [weak self] infos in self?.confirmRemoveSites(infos) }
        sites.processAction = { [weak self] name, action in self?.processAction(name, action) }
        sites.tunnelAction = { [weak self] action in self?.tunnelAction(action) }
        diff.refresh = { [weak self] in self?.scheduleRefresh(immediate: true) }
        diff.openFile = { [weak self] path in self?.openFile(path); self?.showPanel(.files) }
        files.select = { [weak self] path in self?.openFile(path) }
        files.dirty = { [weak self] path in self?.current?.drafts[path]?.dirty == true }
        files.dirtyPaths = { [weak self] folder in
            self?.current?.drafts.contains { ($0.key == folder || $0.key.hasPrefix(folder + "/")) && $0.value.dirty } == true
        }
        files.removed = { [weak self] path, _ in self?.fileRemoved(path) }
        saved = Self.savedProjects()
        guard !separate else { redraw(); return }
        removeOrphanedEnvironments()
        setUpTunnel()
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
            if state.activity.working {
                // The task's worktrees in other repositories have no Claude Code tab: its session works there too.
                state.lastActive = now
                for member in taskWorktrees(of: path) { owner(of: member).states[member]?.lastActive = now }
            }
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

    /// Every terminal tab in the worktree, with the environment's processes marked as such.
    func terminalRecords(at root: URL) -> [TerminalRecord] {
        guard let state = states[root.path], let deck = state.deck else { return [] }
        let processes = Set(state.supervisor?.processes.compactMap(\.session) ?? [])
        return deck.terminalRecords().map { record in
            var record = record
            if processes.contains(record.id) { record.kind = "process" }
            return record
        }
    }

    /// Closes a command tab that Claude Code opened, stopping its command, and returns its last state and output.
    /// Claude Code tabs and the processes the worktree's environment keeps running are not closed this way.
    func closeTerminal(at root: URL, id: UUID) throws -> TerminalRecord {
        guard let state = states[root.path], let deck = state.deck,
              let record = deck.commandRecords(id: id, tailLines: 20).first else {
            throw WorkspaceError("No matching command terminal in this worktree. list_terminals shows the open ones.")
        }
        if let process = state.supervisor?.processes.first(where: { $0.session == id }) {
            throw WorkspaceError("That terminal runs the \(process.spec.name) process, which Hiterminal keeps running. "
                                 + "Use restart_process, or stop it in Sites.")
        }
        deck.closeSession(id)
        return TerminalRecord(id: record.id, title: record.title, command: record.command, worktree: record.worktree,
                              status: record.status == "running" ? "stopped and closed" : "closed",
                              exitCode: record.exitCode, output: record.output, truncated: record.truncated)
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
        sidebarHandle?.isHidden = hidden
        sidebarButton?.state = hidden ? .off : .on
    }

    @objc func toggleNotes() {
        let hidden = !notes.content.isHidden
        setNotesHidden(hidden)
        UserDefaults.standard.set(!hidden, forKey: "notesVisible")
        if !hidden { notes.focus() }
    }

    private func setNotesHidden(_ hidden: Bool) {
        if hidden { mainToNotes?.isActive = false; mainToEdge?.isActive = true }
        else { mainToEdge?.isActive = false; mainToNotes?.isActive = true }
        notes.content.isHidden = hidden
        notesHandle?.isHidden = hidden
        notesButton?.state = hidden ? .off : .on
    }

    /// Drag the Notes pane's edge to change its width; double-click it for the default width. The width is kept.
    private func makeNotesHandle() -> ResizeHandle {
        let handle = ResizeHandle()
        handle.toolTip = "Drag to resize Notes. Double-click to reset."
        handle.setAccessibilityLabel("Resize Notes")
        var start: CGFloat = Self.defaultNotesWidth
        handle.began = { [weak self] in start = self?.notesWidth?.constant ?? Self.defaultNotesWidth }
        handle.dragged = { [weak self] offset in
            guard let self else { return }
            let range = Self.notesWidths
            let limit = min(range.upperBound, max(range.lowerBound, self.body.bounds.width - 420))
            // The pane is on the right, so dragging left widens it.
            self.notesWidth?.constant = min(limit, max(range.lowerBound, (start - offset).rounded()))
        }
        handle.reset = { [weak self] in self?.notesWidth?.constant = Self.defaultNotesWidth }
        handle.ended = { [weak self] in
            guard let width = self?.notesWidth?.constant else { return }
            UserDefaults.standard.set(Double(width), forKey: "notesWidth")
        }
        return handle
    }

    /// Drag the sidebar's edge to change its width; double-click it for the default width. The width is kept.
    private func makeSidebarHandle() -> ResizeHandle {
        let handle = ResizeHandle()
        handle.toolTip = "Drag to resize Projects. Double-click to reset."
        handle.setAccessibilityLabel("Resize Projects")
        var start: CGFloat = Self.defaultSidebarWidth
        handle.began = { [weak self] in start = self?.sidebarWidth?.constant ?? Self.defaultSidebarWidth }
        handle.dragged = { [weak self] offset in
            guard let self else { return }
            let range = Self.sidebarWidths
            // Leave the terminal at least 360 points.
            let limit = min(range.upperBound, max(range.lowerBound, self.body.bounds.width - 360))
            self.sidebarWidth?.constant = min(limit, max(range.lowerBound, (start + offset).rounded()))
        }
        handle.reset = { [weak self] in self?.sidebarWidth?.constant = Self.defaultSidebarWidth }
        handle.ended = { [weak self] in
            guard let width = self?.sidebarWidth?.constant else { return }
            UserDefaults.standard.set(Double(width), forKey: "sidebarWidth")
        }
        return handle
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
        let saved = CGFloat(UserDefaults.standard.double(forKey: "sidebarWidth"))
        let width = sidebar.widthAnchor.constraint(equalToConstant: saved > 0
            ? min(Self.sidebarWidths.upperBound, max(Self.sidebarWidths.lowerBound, saved)) : Self.defaultSidebarWidth)
        width.isActive = true
        sidebarWidth = width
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
            + "\(main.lastPathComponent)-worktrees, then opens it with a Claude Code tab and its own environment. "
            + "Type an existing branch, such as feature/refunds, to open it as the workspace."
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
            let result = Result { try NewWorkspace.make(from: root, name: name) }
            let ready: Bool
            if case .success(let made) = result {
                let main = WorktreePlan.mainCheckout(of: made.folder)
                let plan = try? WorktreePlan.make(main: main, worktree: made.folder.lastPathComponent).available(in: made.folder)
                ready = plan?.isEmpty == false && YerdClient() != nil
            } else { ready = false }
            DispatchQueue.main.async {
                guard let self else { return }
                switch result {
                case .success(let made):
                    let folder = made.folder
                    let target = self.mainWindow ?? self
                    target.open(folder)
                    target.present(restore: false)
                    // An existing worktree keeps the environment it has.
                    if ready && target.current?.prefs.environment == nil { target.setUpEnvironment() }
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
        let members = taskWorktrees(of: path)
        for folder in [path] + members { separateWindows[folder]?.window.close() }
        let record = states[path]?.prefs.environment ?? saved[rows[row].index].environment
        let memberRecords = members.compactMap { folder in
            (states[folder]?.prefs ?? saved.first { $0.path == folder })?.environment.map { (folder, $0) }
        }
        let claudeTabs = states[path]?.deck?.openClaudeTabs ?? 0
        var effects: [String] = []
        if !members.isEmpty {
            let names = members.map { URL(fileURLWithPath: $0).deletingLastPathComponent().lastPathComponent + "/" + URL(fileURLWithPath: $0).lastPathComponent }
            effects.append("removes its task worktrees \(names.joined(separator: ", ")) from Projects"
                           + (memberRecords.isEmpty ? "" : " and stops their processes"))
        }
        if claudeTabs > 0 { effects.append(claudeTabs == 1 ? "closes its Claude Code tab" : "closes its \(claudeTabs) Claude Code tabs") }
        if states[path]?.drafts.values.contains(where: { $0.dirty }) == true { effects.append("discards its unsaved file changes") }
        if let record {
            effects.append("stops its processes and unlinks \((record.sites + record.proxies).joined(separator: ", ")) from Yerd")
        }
        let remove = { [weak self] in
            guard let self else { return }
            if let record { self.tearDown(record, root: URL(fileURLWithPath: path, isDirectory: true), state: self.states[path]) }
            for (folder, record) in memberRecords {
                self.tearDown(record, root: URL(fileURLWithPath: folder, isDirectory: true), state: self.states[folder])
            }
            members.forEach { self.removeProject($0) }
            self.removeProject(path)
        }
        guard !effects.isEmpty else { remove(); return }
        let alert = NSAlert()
        alert.messageText = "Remove \(URL(fileURLWithPath: path).lastPathComponent) from Projects?"
        alert.informativeText = "This " + effects.joined(separator: ", ") + ". The folder, its branch and its Claude Code chats stay."
        alert.addButton(withTitle: "Cancel"); alert.addButton(withTitle: "Remove")
        alert.beginSheetModal(for: window) { answer in
            if answer == .alertSecondButtonReturn { remove() }
        }
    }

    private func removeProject(_ path: String) {
        guard let index = saved.firstIndex(where: { $0.path == path }) else { return }
        let row = rows.firstIndex { $0.index == index } ?? 0
        let removed = saved.remove(at: index)
        if let owner = states[path]?.prefs.taskOwner ?? removed.taskOwner {
            try? TaskWorktree.revokeAccess(to: [path], from: URL(fileURLWithPath: owner, isDirectory: true))
        }
        if let state = states.removeValue(forKey: path) {
            stopProcesses(for: state)
            state.deck?.stop(); state.deck?.content.removeFromSuperview(); state.deck = nil
        }
        updateDockBadge()
        persist()
        if removed.tunnel == true { syncTunnelSites() }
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
        var views: [NSView] = (nested ? [indent] : []) + [icon, text]
        let taskOwner = taskOwner(of: path)
        if taskOwner != nil {
            let link = NSImageView(image: NSImage(systemSymbolName: "link", accessibilityDescription: "Task worktree")!)
            link.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 10, weight: .regular)
            link.contentTintColor = .secondaryLabelColor
            views.append(link)
        }
        views.append(spacer())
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
        let place = taskOwner.map { path + "\nTask worktree of " + URL(fileURLWithPath: $0).lastPathComponent
            + "; its Claude Code session works here" } ?? path
        rowView.toolTip = separateWindows[path] != nil ? place + "\nOpen in its own window"
            : activity?.working == true ? place + "\nClaude Code is working"
            : activity?.attention == true ? place + "\nClaude Code is done or needs you" : place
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
        notes.show(current?.repo.root.path)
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
    /// A file or folder went to the Trash from Files: drop its drafts, and close it if it was open.
    private func fileRemoved(_ path: String) {
        guard let state = current else { return }
        let inside: (String) -> Bool = { $0 == path || $0.hasPrefix(path + "/") }
        state.drafts = state.drafts.filter { !inside($0.key) }
        if let open = state.prefs.filePath ?? state.prefs.env, inside(open) { openFile(nil) } else { persist() }
    }
    @objc func saveFile() { if current?.prefs.panel == .files { files.editor.save() } }
    @objc func toggleMarkdownPreview() { if current?.prefs.panel == .files { files.editor.toggleMarkdown() } }
    private var visibleDeck: TerminalDeck? {
        guard current?.prefs.panel == .terminal else { return nil }
        return current?.deck
    }
    @objc func newClaude() { visibleDeck?.addClaude() }
    @objc func claudeHistory() { visibleDeck?.showHistory() }
    @objc func newShell() { visibleDeck?.addShell() }
    @objc func splitRight() { visibleDeck?.splitRight() }
    @objc func toggleTerminalTabs() { TerminalTabPlacement.toggle() }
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
            let upstreams = Set(SitesPanel.rows(model.snapshot).compactMap(\.upstream))
            model.missing = Set((model.snapshot?.sites ?? []).filter {
                $0.site.kind == "linked" && !FileManager.default.fileExists(atPath: $0.site.documentRoot)
            }.map(\.site.name))
            model.health = Self.probe(Array(upstreams))
            DispatchQueue.main.async {
                guard let self else { return }
                if let snapshot = model.snapshot { self.applyTunnelSites(snapshot) }
                guard token == self.sitesRequest, self.current === state else { return }
                self.sites.update(model)
                self.updateTunnelPanel()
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

    /// Sets up the environment of `target`, or of the shown worktree. Quietly logs a failure instead of showing it,
    /// for a worktree that Claude Code made rather than you.
    func setUpEnvironment(_ target: Worktree? = nil, quietly: Bool = false) {
        guard let state = target ?? current else { return }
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
                case .failure(let error) where quietly:
                    NSLog("Hiterminal could not set up %@: %@", root.path, error.localizedDescription)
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

    /// Sites rows: unlink Yerd sites and remove whole-host proxies, after asking. A worktree environment that had
    /// them forgets them, so removing it later does not fail on them.
    private func confirmRemoveSites(_ infos: [YerdSiteInfo]) {
        let targets = infos.filter(SitesPanel.removable)
        guard !targets.isEmpty else { return }
        let names = targets.map(\.site.name)
        let owners = home.everyPreferences.compactMap { prefs -> String? in
            guard let record = prefs.environment, !Set(record.sites + record.proxies).isDisjoint(with: names),
                  FileManager.default.fileExists(atPath: record.worktree) else { return nil }
            return URL(fileURLWithPath: record.worktree).lastPathComponent
        }
        let alert = NSAlert()
        alert.messageText = targets.count == 1 ? "Remove \(names[0]) from Yerd?" : "Remove \(targets.count) sites from Yerd?"
        var text = (targets.count == 1 ? "" : names.joined(separator: ", ") + "\n\n")
            + "Yerd stops serving \(targets.count == 1 ? "it" : "them"). Folders, files and databases stay."
        if !owners.isEmpty {
            text += " Part of the environment of \(Set(owners).sorted().joined(separator: ", ")); Set Up Again there brings it back."
        }
        alert.informativeText = text
        alert.addButton(withTitle: "Cancel"); alert.addButton(withTitle: "Remove")
        alert.beginSheetModal(for: window) { [weak self] answer in
            guard answer == .alertSecondButtonReturn else { return }
            self?.removeSites(targets)
        }
    }

    private func removeSites(_ targets: [YerdSiteInfo]) {
        environmentQueue.async { [weak self] in
            var removed: [String] = [], errors: [String] = []
            if let client = YerdClient() {
                for info in targets {
                    do {
                        if info.site.kind == "proxy" { try client.removeProxy(info.site.name) } else { try client.unlink(info.site.name) }
                        removed.append(info.site.name)
                    } catch { errors.append(error.localizedDescription) }
                }
            } else { errors.append("Yerd is not installed.") }
            DispatchQueue.main.async {
                guard let self else { return }
                self.forgetSites(Set(removed))
                if !errors.isEmpty {
                    let alert = NSAlert(); alert.messageText = "Some sites were not removed"
                    alert.informativeText = errors.joined(separator: "\n"); alert.beginSheetModal(for: self.window)
                }
                self.refreshSites()
            }
        }
    }

    /// Drops removed sites and proxies from every worktree's environment record.
    private func forgetSites(_ names: Set<String>) {
        guard !names.isEmpty else { return }
        let target = home
        for window in target.allWindows {
            for state in window.states.values {
                guard var record = state.prefs.environment else { continue }
                record.sites.removeAll(where: names.contains); record.proxies.removeAll(where: names.contains)
                state.prefs.environment = record
            }
        }
        for index in target.saved.indices {
            guard var record = target.saved[index].environment else { continue }
            record.sites.removeAll(where: names.contains); record.proxies.removeAll(where: names.contains)
            target.saved[index].environment = record
        }
        target.allWindows.forEach { $0.persist() }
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
        notes.flush()
        separateWindows.values.forEach { $0.shutdown() }
        watcher = nil; pending?.cancel()
        for state in states.values { if let deck = state.deck { state.prefs.claudeTabs = deck.savedClaudeTabs() } }
        persist()
        states.values.forEach { $0.supervisor?.stopAll(); $0.deck?.stop() }
        if !separate { TunnelController.shared.shutdown() }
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
    let trailing: NSView?
    init(controls: NSView, trailing: NSView? = nil) { self.controls = controls; self.trailing = trailing }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.init("inspectors"), .flexibleSpace] + (trailing == nil ? [] : [.init("trailing")])
    }
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { toolbarAllowedItemIdentifiers(toolbar) }
    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: id)
        item.view = id.rawValue == "trailing" ? trailing : controls
        item.label = id.rawValue == "trailing" ? "Notes" : "Workspace"
        return item
    }
}

// MARK: Task worktrees

/// One Claude Code session per task, in the task's own worktree. When the task changes another repository, the
/// session asks over MCP for a worktree there with the task's name, so two tasks never share a checkout.
extension Workspace {
    /// The main checkouts of the repositories in Projects, in sidebar order.
    private var repositories: [String] {
        var seen = Set<String>()
        return saved.map { ProjectTree.mainCheckout(of: $0.path) }.filter { seen.insert($0).inserted }
    }

    private func preferences(at path: String) -> Preferences? {
        owner(of: path).states[path]?.prefs ?? states[path]?.prefs ?? saved.first { $0.path == path }
    }

    /// The task worktree that owns the one at `path`, while that owner is still in Projects.
    private func taskOwner(of path: String) -> String? {
        preferences(at: path)?.taskOwner.flatMap { owner in saved.contains { $0.path == owner } ? owner : nil }
    }

    /// The worktree whose Claude Code session runs the task at `path`: its owner, or itself.
    private func taskRoot(of path: String) -> String { taskOwner(of: path) ?? path }

    /// The worktrees the task at `root` made in other repositories.
    func taskWorktrees(of root: String) -> [String] {
        saved.map(\.path).filter { $0 != root && preferences(at: $0)?.taskOwner == root }
    }

    func repositoryRecords(for caller: URL) -> [RepositoryRecord] {
        let root = taskRoot(of: caller.path)
        let rootMain = ProjectTree.mainCheckout(of: root)
        let members = taskWorktrees(of: root)
        let isTask = TaskWorktree.task(of: URL(fileURLWithPath: root, isDirectory: true)) != nil
        return repositories.map { main in
            var record = RepositoryRecord(name: URL(fileURLWithPath: main).lastPathComponent, path: main)
            if main == rootMain {
                record.worktree = root
                record.branch = (try? GitRepository(folder: URL(fileURLWithPath: root, isDirectory: true)))?.branch()
                record.role = isTask ? "this task's own worktree, where Claude Code runs" : "the main checkout, where Claude Code runs"
            } else if let member = members.first(where: { ProjectTree.mainCheckout(of: $0) == main }) {
                record.worktree = member
                record.branch = URL(fileURLWithPath: member).lastPathComponent
                record.role = "this task's worktree"
            }
            return record
        }
    }

    /// This task's worktree in the named repository, for tools called with repo.
    func taskWorktree(in name: String, for caller: URL) throws -> GitRepository {
        let root = taskRoot(of: caller.path)
        let main = try TaskWorktree.repository(named: name, among: repositories)
        if main == ProjectTree.mainCheckout(of: root) { return try GitRepository(folder: URL(fileURLWithPath: root, isDirectory: true)) }
        guard let member = taskWorktrees(of: root).first(where: { ProjectTree.mainCheckout(of: $0) == main }) else {
            throw WorkspaceError("This task has no worktree in \(URL(fileURLWithPath: main).lastPathComponent) yet. Call create_task_worktree first.")
        }
        return try GitRepository(folder: URL(fileURLWithPath: member, isDirectory: true))
    }

    /// Why `folder` cannot be the worktree of the task at `root`: another task owns it or works in it.
    private func conflict(at folder: String, root: String) -> String? {
        let name = URL(fileURLWithPath: folder).lastPathComponent
        if let other = taskOwner(of: folder), other != root {
            return "\(folder) is the \(name) worktree of another task, in \(other). Rename this task's worktree, or finish that task first."
        }
        guard taskOwner(of: folder) == nil else { return nil }
        let tabs = owner(of: folder).states[folder]?.deck?.openClaudeTabs ?? preferences(at: folder)?.claudeTabs?.count ?? 0
        if tabs > 0 || !taskWorktrees(of: folder).isEmpty {
            return "\(folder) is where another Claude Code session works on its own \(name) task. Rename this task's worktree, or finish that task first."
        }
        return nil
    }

    /// New Workspace for Claude Code: a branch and worktree for a separate task in a repository in Projects, listed
    /// there with its own Claude Code tab and environment. The window switches to it only when `open` is set.
    func createWorkspace(_ name: String, repo: String?, base: String?, open: Bool, for caller: URL,
                         completion: @escaping (Result<RepositoryRecord, Error>) -> Void) {
        let main: URL
        do {
            let path = try repo.map { try TaskWorktree.repository(named: $0, among: repositories) }
                ?? ProjectTree.mainCheckout(of: taskRoot(of: caller.path))
            main = URL(fileURLWithPath: path, isDirectory: true)
            let folder = NewWorkspace.folder(for: main, name: name)
            if let reason = conflict(at: folder.path, root: taskRoot(of: caller.path)) { throw WorkspaceError(reason) }
        } catch {
            completion(.failure(error)); return
        }
        environmentQueue.async { [weak self] in
            let result = Result { () -> (made: NewWorkspace.Made, plan: Bool) in
                let made = try NewWorkspace.make(from: main, name: name, base: base)
                let plan = try? WorktreePlan.make(main: main, worktree: made.folder.lastPathComponent).available(in: made.folder)
                return (made, plan?.isEmpty == false && YerdClient() != nil)
            }
            DispatchQueue.main.async {
                guard let self else { completion(.failure(WorkspaceError("Hiterminal is closing."))); return }
                completion(Result {
                    let (made, plan) = try result.get()
                    if !made.created, let reason = self.conflict(at: made.folder.path, root: self.taskRoot(of: caller.path)) {
                        throw WorkspaceError(reason)
                    }
                    let target = self.mainWindow ?? self
                    let state = target.prepare(try GitRepository(folder: made.folder), startWithClaude: true)
                    target.persist(); target.refreshSidebar()
                    if open { target.open(made.folder); target.present(restore: false) }
                    if plan && state.prefs.environment == nil { target.setUpEnvironment(state, quietly: true) }
                    var record = RepositoryRecord(name: main.lastPathComponent, path: main.path, worktree: made.folder.path,
                                                  branch: made.branch,
                                                  role: made.created ? "a new workspace with its own Claude Code tab"
                                                      : "an existing worktree of this branch, now a workspace in Projects with a Claude Code tab",
                                                  created: made.created, basedOn: made.base)
                    record.access = "This session cannot edit it. Its own Claude Code tab works there; open it in Hiterminal's Projects."
                        + (plan ? " Hiterminal is setting up its environment; Sites shows its URLs." : "")
                    return record
                })
            }
        }
    }

    /// Makes or reuses the task's worktree in another repository, without switching the window to it: it appears
    /// under its project in Projects, gets an environment when the main checkout has one, and the task's Claude Code
    /// session may read and edit it.
    func createTaskWorktree(_ name: String, for caller: URL, completion: @escaping (Result<RepositoryRecord, Error>) -> Void) {
        let root = taskRoot(of: caller.path)
        let rootURL = URL(fileURLWithPath: root, isDirectory: true)
        let task: String, main: URL
        do {
            guard let found = TaskWorktree.task(of: rootURL) else {
                throw WorkspaceError("Claude Code runs in the main checkout of \(rootURL.lastPathComponent), so there is no task to name the "
                                     + "worktree after. Start the task in its own worktree first: right-click the project and choose New Workspace….")
            }
            main = URL(fileURLWithPath: try TaskWorktree.repository(named: name, among: repositories), isDirectory: true)
            guard main.path != ProjectTree.mainCheckout(of: root) else {
                throw WorkspaceError("\(main.lastPathComponent) is this task's own repository. Edit \(root) in place.")
            }
            task = found
            if let reason = conflict(at: NewWorkspace.folder(for: main, name: task).path, root: root) { throw WorkspaceError(reason) }
        } catch {
            completion(.failure(error)); return
        }
        environmentQueue.async { [weak self] in
            let result = Result { () -> (folder: URL, created: Bool, base: String?, plan: Bool) in
                let made = try TaskWorktree.ensure(task: task, in: main)
                let plan = try? WorktreePlan.make(main: main, worktree: made.folder.lastPathComponent).available(in: made.folder)
                return (made.folder, made.created, made.base, plan?.isEmpty == false && YerdClient() != nil)
            }
            DispatchQueue.main.async {
                guard let self else { completion(.failure(WorkspaceError("Hiterminal is closing."))); return }
                completion(Result {
                    let made = try result.get()
                    let path = made.folder.path
                    if let reason = self.conflict(at: path, root: root) { throw WorkspaceError(reason) }
                    let window = self.owner(of: path)
                    let state = window.prepare(try GitRepository(folder: made.folder), startWithClaude: false)
                    state.prefs.taskOwner = root
                    window.persist(); self.persist(); self.refreshSidebar()
                    var record = RepositoryRecord(name: main.lastPathComponent, path: main.path, worktree: path,
                                                  branch: made.folder.lastPathComponent, role: "this task's worktree",
                                                  created: made.created, basedOn: made.base)
                    do {
                        try TaskWorktree.grantAccess(to: [path], from: rootURL)
                        record.access = "Listed as an additional directory in \(root)/\(TaskWorktree.settingsPath), which Claude Code "
                            + "reloads. If an edit there still asks for permission, the session has not picked it up yet."
                    } catch {
                        record.access = "Not listed as an additional directory: \(error.localizedDescription) Edits there ask for permission."
                    }
                    if made.plan && state.prefs.environment == nil { window.setUpEnvironment(state, quietly: true) }
                    return record
                })
            }
        }
    }
}
