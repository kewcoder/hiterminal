import AppKit

/// Runs one Cloudflare tunnel for the connected worktrees: `cloudflared` with a config Hiterminal writes,
/// and the local proxy that its `*.domain` rule points to. The tunnel stops when Hiterminal quits.
final class TunnelController {
    static let shared = TunnelController()

    struct Status {
        var installed = false
        var version: String?
        var loggedIn = false
        var loading = true
        var tunnels: [CloudflareTunnel] = []
        var error: String?
    }

    private(set) var status = Status()
    private(set) var running = false
    private(set) var runningID: String?
    private(set) var connections = 0
    private(set) var lastError: String?
    private(set) var log: [String] = []
    private(set) var sites: [TunnelSite] = []
    var tld = "test"
    /// The last Yerd snapshot, which the worktrees' sites come from.
    var snapshot: YerdSnapshot?
    var onChange: (() -> Void)?

    private var process: Process?
    private var stopping = false
    private var restartWhenStopped: ((Error?) -> Void)?
    /// Whether `*.domain` resolves, by domain, once checked.
    private(set) var dnsReady: [String: Bool] = [:]
    private var checkingDNS = Set<String>()
    private let proxy = TunnelProxy()
    private var proxyPort: Int?
    private var fallback: URL?
    private let queue = DispatchQueue(label: "Hiterminal.tunnel", qos: .userInitiated)

    static var folder: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Hiterminal/tunnels", isDirectory: true)
    }
    private static var pidFile: URL { folder.appendingPathComponent("cloudflared.pid") }

    init() { Self.stopOrphan() }

    // MARK: Choices kept between launches

    var selectedID: String? {
        get { UserDefaults.standard.string(forKey: "tunnelSelected") }
        set { UserDefaults.standard.set(newValue, forKey: "tunnelSelected") }
    }

    var selected: CloudflareTunnel? { status.tunnels.first { $0.id == selectedID } }

    /// Whether the tunnel was running when Hiterminal last quit, so it starts again with the app.
    var wantsRunning: Bool {
        get { UserDefaults.standard.bool(forKey: "tunnelRunning") }
        set { UserDefaults.standard.set(newValue, forKey: "tunnelRunning") }
    }

    func domain(for id: String) -> String {
        let saved = UserDefaults.standard.dictionary(forKey: "tunnelDomains") as? [String: String] ?? [:]
        if let domain = saved[id] { return domain }
        guard let tunnel = status.tunnels.first(where: { $0.id == id }) else { return "" }
        return Self.guessDomain(TunnelConfig.userRules(Self.userConfig(), tunnel: tunnel))
    }

    func setDomain(_ domain: String, for id: String) {
        var saved = UserDefaults.standard.dictionary(forKey: "tunnelDomains") as? [String: String] ?? [:]
        saved[id] = domain.trimmingCharacters(in: CharacterSet(charactersIn: " .*")).lowercased()
        UserDefaults.standard.set(saved, forKey: "tunnelDomains")
    }

    /// The domain of the person's own rules for this tunnel: `runtime.example.com` gives `example.com`.
    static func guessDomain(_ rules: [TunnelConfig.Rule]) -> String {
        let hosts = rules.compactMap(\.hostname).map { $0.hasPrefix("*.") ? String($0.dropFirst(2)) : $0 }
        let shortest = hosts.min { $0.split(separator: ".").count < $1.split(separator: ".").count }
        return shortest.map { $0.split(separator: ".").suffix(2).joined(separator: ".") } ?? ""
    }

    static func userConfig() -> String {
        (try? String(contentsOf: Cloudflared.folder.appendingPathComponent("config.yml"), encoding: .utf8))
            ?? (try? String(contentsOf: Cloudflared.folder.appendingPathComponent("config.yaml"), encoding: .utf8)) ?? ""
    }

    var map: TunnelMap {
        TunnelMap(domain: runningID.map(domain(for:)) ?? selectedID.map(domain(for:)) ?? "", tld: tld, sites: sites)
    }

    // MARK: Status

    func refresh() {
        status.loading = true; onChange?()
        queue.async { [weak self] in
            var status = Status(loading: false)
            if let client = Cloudflared() {
                status.installed = true
                status.version = client.version()
                status.loggedIn = Cloudflared.isLoggedIn
                if status.loggedIn {
                    do { status.tunnels = try client.tunnels() } catch { status.error = error.localizedDescription }
                }
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.status = status
                if self.selectedID == nil || !status.tunnels.contains(where: { $0.id == self.selectedID }) {
                    if !status.tunnels.isEmpty { self.selectedID = status.tunnels.first { Cloudflared.credentials(for: $0.id) != nil }?.id
                        ?? status.tunnels.first?.id }
                }
                self.onChange?()
            }
        }
    }

    func create(_ name: String, completion: @escaping (Error?) -> Void) {
        queue.async {
            var failure: Error?
            do {
                guard let client = Cloudflared() else { throw WorkspaceError("cloudflared is not installed.") }
                try client.create(name)
                let tunnels = try client.tunnels()
                DispatchQueue.main.async { self.selectedID = tunnels.first { $0.name == name }?.id ?? self.selectedID }
            } catch { failure = error }
            DispatchQueue.main.async { completion(failure); self.refresh() }
        }
    }

    /// Whether `*.domain` resolves, which a wildcard DNS record pointing to the tunnel makes true.
    static func wildcardResolves(_ domain: String) -> Bool {
        guard !domain.isEmpty else { return false }
        var hints = addrinfo(), result: UnsafeMutablePointer<addrinfo>?
        hints.ai_socktype = SOCK_STREAM
        let found = getaddrinfo("hiterminal-\(UUID().uuidString.prefix(8).lowercased()).\(domain)", "443", &hints, &result) == 0
        if let result { freeaddrinfo(result) }
        return found
    }

    // MARK: Sites

    /// Changes which worktree sites the tunnel serves. Running tunnels pick this up without a restart.
    func update(sites: [TunnelSite]) {
        self.sites = sites
        proxy.update(map: map, fallback: fallback)
        onChange?()
    }

    // MARK: Running

    func start(completion: @escaping (Error?) -> Void) {
        guard !running else { return completion(nil) }
        guard let client = Cloudflared() else { return completion(WorkspaceError("cloudflared is not installed.")) }
        guard let tunnel = selected else { return completion(WorkspaceError("Choose a tunnel first.")) }
        let domain = domain(for: tunnel.id)
        guard domain.contains(".") else { return completion(WorkspaceError("Enter the domain this tunnel serves, such as example.com.")) }
        guard let credentials = Cloudflared.credentials(for: tunnel.id) else {
            return completion(WorkspaceError("\(tunnel.name) was created on another computer, so its credentials file is not in ~/.cloudflared. Create a tunnel here, or copy \(tunnel.id).json from that computer."))
        }
        withProxyPort { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let error): completion(error)
            case .success(let port):
                let made = TunnelConfig.make(tunnel: tunnel.id, credentials: credentials.path, domain: domain, proxyPort: port,
                                             userRules: TunnelConfig.userRules(Self.userConfig(), tunnel: tunnel),
                                             apex: self.sites.contains(where: \.apex))
                self.fallback = made.fallback.flatMap(URL.init(string:))
                let file = Self.folder.appendingPathComponent(tunnel.id + ".yml")
                self.queue.async {
                    do {
                        try FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
                        try Data(made.yaml.utf8).write(to: file, options: .atomic)
                        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
                        try client.validate(config: file)
                        DispatchQueue.main.async {
                            do { try self.launch(client, config: file, tunnel: tunnel.id); completion(nil) }
                            catch { completion(error) }
                        }
                    } catch { DispatchQueue.main.async { completion(error) } }
                }
            }
        }
    }

    private func withProxyPort(_ completion: @escaping (Result<Int, Error>) -> Void) {
        if let proxyPort { return completion(.success(proxyPort)) }
        proxy.start { [weak self] result in
            if case .success(let port) = result { self?.proxyPort = port }
            completion(result)
        }
    }

    private func launch(_ client: Cloudflared, config: URL, tunnel: String) throws {
        let task = Process(), pipe = Pipe()
        task.executableURL = URL(fileURLWithPath: client.executable)
        task.arguments = ["tunnel", "--config", config.path, "run", tunnel]
        var environment = ProcessInfo.processInfo.environment
        environment["NO_AUTOUPDATE"] = "true"
        environment["TUNNEL_GRACE_PERIOD"] = "2s"
        task.environment = environment
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = pipe; task.standardError = pipe
        var partial = ""
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { handle.readabilityHandler = nil; return }
            partial += String(decoding: data, as: UTF8.self)
            var lines = partial.components(separatedBy: "\n")
            partial = lines.removeLast()
            DispatchQueue.main.async { self?.received(lines) }
        }
        task.terminationHandler = { [weak self] finished in
            DispatchQueue.main.async { self?.ended(finished) }
        }
        log = []; lastError = nil; connections = 0; stopping = false
        try task.run()
        process = task; running = true; runningID = tunnel; wantsRunning = true
        try? String(task.processIdentifier).write(to: Self.pidFile, atomically: true, encoding: .utf8)
        proxy.update(map: map, fallback: fallback)
        onChange?()
    }

    private func received(_ lines: [String]) {
        for line in lines where !line.isEmpty {
            log.append(line)
            if line.contains("Registered tunnel connection") { connections += 1 }
            if line.contains("Unregistered tunnel connection") || line.contains("Connection terminated") {
                connections = max(0, connections - 1)
            }
            // Once connected, errors are about single requests (an origin that is down), not the tunnel.
            if line.contains(" ERR ") && connections == 0 { lastError = Self.message(of: line) }
        }
        if log.count > 600 { log.removeFirst(log.count - 600) }
        onChange?()
    }

    /// The readable part of a cloudflared log line, without its timestamp and level.
    static func message(of line: String) -> String {
        guard let range = line.range(of: " ERR ") else { return line }
        return line[range.upperBound...].trimmingCharacters(in: .whitespaces)
    }

    private func ended(_ task: Process) {
        guard task === process else { return }
        process = nil; running = false; runningID = nil; connections = 0
        try? FileManager.default.removeItem(at: Self.pidFile)
        if !stopping && lastError == nil { lastError = "cloudflared exited with status \(task.terminationStatus)." }
        onChange?()
        if let completion = restartWhenStopped {
            restartWhenStopped = nil
            start(completion: completion)
        }
    }

    func stop() {
        wantsRunning = false
        stopping = true
        process?.terminate()
    }

    /// Stops the tunnel and starts it again with the current choices, such as another tunnel or domain.
    func restart(completion: @escaping (Error?) -> Void) {
        guard running else { return start(completion: completion) }
        restartWhenStopped = completion
        stopping = true
        process?.terminate()
    }

    func checkDNS(_ domain: String) {
        guard !domain.isEmpty, dnsReady[domain] != true, !checkingDNS.contains(domain) else { return }
        checkingDNS.insert(domain)
        queue.async {
            let found = Self.wildcardResolves(domain)
            DispatchQueue.main.async {
                self.checkingDNS.remove(domain)
                if self.dnsReady[domain] != found { self.dnsReady[domain] = found; self.onChange?() }
            }
        }
    }

    /// Ends cloudflared before Hiterminal quits, waiting briefly so it unregisters from Cloudflare.
    func shutdown() {
        stopping = true
        guard let process, process.isRunning else { return }
        process.terminate()
        let deadline = Date().addingTimeInterval(3)
        while process.isRunning && Date() < deadline { usleep(50_000) }
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        try? FileManager.default.removeItem(at: Self.pidFile)
        proxy.stop()
    }

    /// Stops a cloudflared that a crashed Hiterminal left running with one of its configs.
    private static func stopOrphan() {
        guard let text = try? String(contentsOf: pidFile, encoding: .utf8), let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines))
        else { return }
        try? FileManager.default.removeItem(at: pidFile)
        let ps = Process(), pipe = Pipe()
        ps.executableURL = URL(fileURLWithPath: "/bin/ps")
        ps.arguments = ["-p", String(pid), "-o", "command="]
        ps.standardOutput = pipe; ps.standardError = FileHandle.nullDevice
        guard (try? ps.run()) != nil else { return }
        let command = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        ps.waitUntilExit()
        if command.contains("cloudflared") && command.contains(folder.path) { kill(pid, SIGTERM) }
    }
}
