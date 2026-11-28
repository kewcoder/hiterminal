import AppKit

/// Runs a worktree's `[process.*]` commands in their own terminal tabs, restarts them when they crash, checks their
/// health, and stops them after the worktree has been idle.
final class ProcessSupervisor {
    struct Managed {
        let spec: ProjectConfig.Process
        var port: Int?
        var url: String?
        var session: UUID?
        var state = "stopped"
        var healthy: Bool?
        var failures: [Date] = []
        var nextStart: Date?
        var wanted = false
        var idle = false
    }

    private(set) var processes: [Managed]
    let root: URL
    let context: TemplateContext
    weak var deck: TerminalDeck?
    var onChange: (() -> Void)?
    var isIdle: () -> Bool = { false }
    private var timer: Timer?
    private var ticks = 0
    private let order: [String]

    init(root: URL, config: ProjectConfig, record: EnvironmentRecord, context: TemplateContext, deck: TerminalDeck, tld: String) {
        self.root = root
        self.context = context
        self.deck = deck
        order = config.processesInStartOrder.map(\.name)
        processes = config.processesInStartOrder.map { spec in
            let port = spec.port ?? record.ports[spec.name]
            var managed = Managed(spec: spec, port: port)
            if let template = spec.proxy {
                var local = context; local.port = port
                let domain = local.render(template)
                managed.url = "https://" + (domain.hasPrefix("*.") ? String(domain.dropFirst(2)) : domain) + "." + tld
            } else if let port {
                managed.url = "http://127.0.0.1:\(port)"
            }
            return managed
        }
    }

    var rows: [SitesPanel.ProcessRow] {
        processes.map { .init(name: $0.spec.name, state: $0.state, port: $0.port, url: $0.url, healthy: $0.healthy) }
    }

    func startAll() {
        for index in processes.indices where processes[index].spec.autostart { processes[index].wanted = true; launch(index) }
        schedule(); onChange?()
    }

    /// Starts again what idle time stopped.
    func resume() {
        for index in processes.indices where processes[index].idle {
            processes[index].idle = false; processes[index].wanted = true; launch(index)
        }
        schedule(); onChange?()
    }

    func start(_ name: String) {
        guard let index = index(name) else { return }
        processes[index].wanted = true; processes[index].failures = []; launch(index)
        schedule(); onChange?()
    }

    func stop(_ name: String) {
        guard let index = index(name) else { return }
        halt(index); onChange?()
    }

    func restart(_ name: String) {
        guard let index = index(name) else { return }
        halt(index)
        processes[index].wanted = true
        processes[index].state = "restarting"
        processes[index].nextStart = Date().addingTimeInterval(0.6)
        schedule(); onChange?()
    }

    func stopAll() {
        for index in processes.indices { halt(index) }
        timer?.invalidate(); timer = nil
    }

    func session(of name: String) -> UUID? { index(name).flatMap { processes[$0].session } }

    func log(of name: String, lines: Int) -> String? {
        guard let id = session(of: name), let session = deck?.session(id) else { return nil }
        return session.commandSnapshot(tabName: name, tailLines: lines).output
    }

    private func index(_ name: String) -> Int? { processes.firstIndex { $0.spec.name == name } }

    private func halt(_ index: Int) {
        processes[index].wanted = false
        processes[index].nextStart = nil
        processes[index].healthy = nil
        if let id = processes[index].session { deck?.session(id)?.terminate() }
        processes[index].state = "stopped"
    }

    private func launch(_ index: Int) {
        guard let deck else { return }
        processes[index].nextStart = nil
        if let id = processes[index].session, let session = deck.session(id) {
            if !session.running { session.start() }
        } else {
            let session = deck.runProcess(command(for: processes[index]), title: "▶ " + processes[index].spec.name)
            processes[index].session = session.id
        }
        processes[index].state = "running"
    }

    /// The shell line for a process: its folder, `PORT`, Yerd's CA for Node and Bun, its own env, then its command.
    func command(for managed: Managed) -> String {
        var local = context; local.port = managed.port
        var env: [String: String] = [:]
        if let port = managed.port { env["PORT"] = String(port) }
        let ca = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/io.yerd.Yerd/ca.cert.pem").path
        if FileManager.default.fileExists(atPath: ca) { env["NODE_EXTRA_CA_CERTS"] = ca }
        for (key, value) in managed.spec.env { env[key] = local.render(value) }
        let folder = root.appendingPathComponent(managed.spec.cwd).path
        let exports = env.keys.sorted().map { "\($0)=" + Self.quote(env[$0]!) }.joined(separator: " ")
        return "cd " + Self.quote(folder) + (exports.isEmpty ? "" : " && export " + exports) + " && " + local.render(managed.spec.run)
    }

    static func quote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    /// Waits longer after each crash: 1, 2, 4, 8, 16 then 30 seconds.
    static func backoff(after failures: Int) -> TimeInterval { min(30, pow(2, Double(max(0, failures - 1)))) }

    private func schedule() {
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func tick(now: Date = Date()) {
        ticks += 1
        var changed = false
        if isIdle(), processes.contains(where: { $0.wanted }) {
            for index in processes.indices where processes[index].wanted {
                halt(index); processes[index].idle = true; processes[index].state = "idle"
            }
            onChange?()
            return
        }
        for index in processes.indices where processes[index].wanted {
            if let start = processes[index].nextStart {
                if start <= now { launch(index); changed = true }
                continue
            }
            guard let id = processes[index].session, let session = deck?.session(id), session.exited else { continue }
            processes[index].healthy = nil
            processes[index].failures = processes[index].failures.filter { now.timeIntervalSince($0) < 120 } + [now]
            let failures = processes[index].failures.count
            if processes[index].spec.restart && failures <= 5 {
                processes[index].state = "restarting"
                processes[index].nextStart = now.addingTimeInterval(Self.backoff(after: failures))
            } else {
                processes[index].wanted = false
                processes[index].state = session.exitCode == 0 ? "exited" : "failed"
            }
            changed = true
        }
        if ticks % 5 == 0 { checkHealth() }
        if changed { onChange?() }
    }

    private func checkHealth() {
        let targets = processes.compactMap { managed -> (String, String)? in
            guard managed.wanted, managed.state == "running", let port = managed.port else { return nil }
            return (managed.spec.name, "http://127.0.0.1:\(port)" + (managed.spec.health ?? ""))
        }
        guard !targets.isEmpty else { return }
        DispatchQueue.global().async { [weak self] in
            let results = Workspace.probe(targets.map(\.1))
            DispatchQueue.main.async {
                guard let self else { return }
                var changed = false
                for (name, url) in targets {
                    guard let index = self.index(name), self.processes[index].state == "running" else { continue }
                    let healthy = results[url] ?? false
                    if self.processes[index].healthy != healthy { self.processes[index].healthy = healthy; changed = true }
                }
                if changed { self.onChange?() }
            }
        }
    }
}

extension Workspace {
    func processRows(for state: Worktree) -> [SitesPanel.ProcessRow] { state.supervisor?.rows ?? [] }

    /// Starts the worktree's processes, or resumes the ones idle time stopped.
    func startProcesses(for state: Worktree) {
        guard let record = state.prefs.environment, let deck = state.deck else { return }
        if let supervisor = state.supervisor { supervisor.resume(); return }
        guard let (config, main) = try? ProjectConfig.load(for: state.repo.root), !config.processes.isEmpty else { return }
        let environment = WorktreeEnvironment(root: state.repo.root, main: main, config: config, yerd: YerdClient { _ in Data() })
        var context = environment.context(ports: record.ports)
        if let database = record.database { context.database = database }
        let supervisor = ProcessSupervisor(root: state.repo.root, config: config, record: record, context: context, deck: deck,
                                           tld: "test")
        let idle = TimeInterval(max(1, config.idleMinutes) * 60)
        supervisor.isIdle = { [weak self, weak state] in
            guard let self, let state else { return false }
            return self.current !== state && Date().timeIntervalSince(state.lastActive) > idle
        }
        supervisor.onChange = { [weak self, weak state] in
            guard let self, let state, self.current === state else { return }
            self.updateProcessRows(state.supervisor?.rows ?? [])
        }
        state.supervisor = supervisor
        supervisor.startAll()
    }

    func stopProcesses(for state: Worktree) {
        state.supervisor?.stopAll()
        state.supervisor = nil
    }

    func processAction(_ name: String, _ action: String) {
        guard let state = current, let supervisor = state.supervisor else { return }
        switch action {
        case "start": supervisor.start(name)
        case "stop": supervisor.stop(name)
        case "restart": supervisor.restart(name)
        case "log":
            if let id = supervisor.session(of: name) { showPanel(.terminal); state.deck?.show(id) }
        case "send":
            let output = supervisor.log(of: name, lines: 60) ?? ""
            showPanel(.terminal)
            if state.deck?.sendToClaude("Recent output of the \(name) process:\n```\n\(output)\n```\n") != true {
                let alert = NSAlert(); alert.messageText = "No running Claude Code tab in this worktree"
                alert.beginSheetModal(for: window)
            }
        default: break
        }
    }

    // MARK: Environment tools for Claude Code (MCP)

    func environmentStatus(at root: URL) -> EnvironmentStatus? {
        guard let state = states[root.path] else { return nil }
        let record = state.prefs.environment
        return EnvironmentStatus(worktree: root.path, domain: record.map { $0.domain + ".test" }, sites: record?.sites ?? [],
                                 proxies: record?.proxies ?? [], database: record?.database,
                                 processes: (state.supervisor?.rows ?? []).map {
                                     .init(name: $0.name, state: $0.state, port: $0.port, url: $0.url, healthy: $0.healthy)
                                 })
    }

    func processLog(at root: URL, name: String, lines: Int) throws -> String {
        guard let supervisor = states[root.path]?.supervisor, supervisor.session(of: name) != nil else {
            throw WorkspaceError("No process named \(name) runs in this worktree.")
        }
        return supervisor.log(of: name, lines: lines) ?? ""
    }

    func restartProcess(at root: URL, name: String) throws {
        guard let supervisor = states[root.path]?.supervisor, supervisor.processes.contains(where: { $0.spec.name == name }) else {
            throw WorkspaceError("No process named \(name) is configured for this worktree.")
        }
        supervisor.restart(name)
    }
}
