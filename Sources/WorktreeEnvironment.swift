import Foundation

/// What Hiterminal set up for one worktree, kept so it can be torn down after the worktree is gone.
struct EnvironmentRecord: Codable, Equatable {
    var worktree: String
    var slug: String
    var domain: String
    var sites: [String]
    var proxies: [String] = []
    var ports: [String: Int] = [:]
    /// Set when the worktree uses its own database instead of the shared one.
    var database: String?
}

enum DatabaseMode: String, Codable { case shared, own }

/// Gives a worktree its own environment from the main checkout's `hiterminal.toml`: copied and cloned files, `.env`
/// values, and Yerd sites on the worktree's own domain. The database stays shared unless `own` is chosen.
struct WorktreeEnvironment {
    let root: URL
    let main: URL
    let config: ProjectConfig
    let yerd: YerdClient
    var tld = "test"

    var isMainCheckout: Bool { root.standardizedFileURL.path == main.standardizedFileURL.path }

    func context(database: Bool = false, ports: [String: Int] = [:]) -> TemplateContext {
        var context = TemplateContext(worktree: TemplateContext.slug(root.lastPathComponent))
        context.root = root.path; context.main = main.path; context.ports = ports
        context.domain = context.render(config.domain)
        if database, let db = config.database { context.database = context.render(db.name) }
        return context
    }

    /// Prepares files and Yerd sites, and returns the record plus the shell script of setup commands, which the caller
    /// runs in a visible terminal.
    func provision(mode: DatabaseMode = .shared, ports: [String: Int] = [:],
                   previous: EnvironmentRecord? = nil) throws -> (EnvironmentRecord, String?) {
        guard !isMainCheckout else {
            throw WorkspaceError("The main checkout keeps its own setup. Open a linked worktree to give it an environment.")
        }
        let own = mode == .own
        if own && config.database == nil {
            throw WorkspaceError("hiterminal.toml has no [worktree.database] section for a worktree database.")
        }
        let context = self.context(database: own, ports: ports)
        let fm = FileManager.default
        for path in config.copy {
            let source = main.appendingPathComponent(path), target = root.appendingPathComponent(path)
            guard !fm.fileExists(atPath: target.path), fm.fileExists(atPath: source.path) else { continue }
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.copyItem(at: source, to: target)
        }
        for path in config.clone {
            let source = main.appendingPathComponent(path), target = root.appendingPathComponent(path)
            guard !fm.fileExists(atPath: target.path), fm.fileExists(atPath: source.path) else { continue }
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Self.clone(source, to: target)
        }
        var files = config.env
        if own, let db = config.database { for (file, values) in db.env { files[file, default: [:]].merge(values) { $1 } } }
        for (path, values) in files.sorted(by: { $0.key < $1.key }) {
            try Self.writeEnv(root.appendingPathComponent(path), values.mapValues(context.render))
        }
        var record = EnvironmentRecord(worktree: root.path, slug: context.worktree, domain: context.domain, sites: [],
                                       ports: ports, database: own ? context.database : nil)
        // Setting up again replaces what the last setup created, so a renamed domain leaves nothing behind.
        for name in previous?.sites ?? [] { try? yerd.unlink(name) }
        for name in previous?.proxies ?? [] { try? yerd.removeProxy(name) }
        for site in config.sites {
            let name = context.render(site.name)
            try yerd.link(name, path: root.appendingPathComponent(site.path).path)
            record.sites.append(name)
            if let php = site.php { try yerd.usePHP(name, php) }
            try yerd.secure(name)
            for domain in site.domains.map(context.render) where domain != name {
                try yerd.addDomain(name, domain, tld: tld)
            }
        }
        for process in config.processes {
            guard let template = process.proxy, let port = process.port ?? ports[process.name] else { continue }
            var local = context; local.port = port
            let domain = local.render(template)
            let name = domain.hasPrefix("*.") ? String(domain.dropFirst(2)) : domain
            try yerd.addProxy(name, target: "http://127.0.0.1:\(port)")
            record.proxies.append(name)
            try yerd.secure(name)
            if domain.hasPrefix("*.") { try yerd.addDomain(name, domain, tld: tld) }
        }
        var commands: [String] = []
        if own, let db = config.database { commands += [db.create, db.setup].compactMap { $0 }.map(context.render) }
        commands += config.setup.map(context.render)
        return (record, commands.isEmpty ? nil : Self.script(commands))
    }

    /// Removes the record's Yerd sites and proxies, and returns the script that drops its own database, if any.
    func teardown(_ record: EnvironmentRecord) -> (errors: [String], script: String?) {
        var errors: [String] = []
        for site in record.sites { do { try yerd.unlink(site) } catch { errors.append(error.localizedDescription) } }
        for proxy in record.proxies { do { try yerd.removeProxy(proxy) } catch { errors.append(error.localizedDescription) } }
        var script: String?
        if let name = record.database, let drop = config.database?.drop {
            var context = self.context(); context.database = name
            script = Self.script([context.render(drop)])
        }
        return (errors, script)
    }

    static func script(_ commands: [String]) -> String {
        "set -e\n" + commands.joined(separator: "\n")
    }

    /// Copies a folder with APFS clones, so `vendor` or `node_modules` cost no extra disk until a file changes.
    static func clone(_ source: URL, to target: URL) throws {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/cp")
        task.arguments = ["-c", "-R", source.path, target.path]
        task.standardOutput = FileHandle.nullDevice; task.standardError = FileHandle.nullDevice
        try task.run(); task.waitUntilExit()
        guard task.terminationStatus == 0 else { throw WorkspaceError("Could not clone \(source.lastPathComponent) into the worktree.") }
    }

    static func writeEnv(_ url: URL, _ values: [String: String]) throws {
        let fm = FileManager.default
        let existing = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        let permissions = (try? fm.attributesOfItem(atPath: url.path)[.posixPermissions]) as? NSNumber
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(EnvFile.merge(existing, values).utf8).write(to: url, options: .atomic)
        try fm.setAttributes([.posixPermissions: permissions ?? NSNumber(value: 0o600)], ofItemAtPath: url.path)
    }
}

/// Hands out free loopback ports for worktree processes, skipping ports already in use or already given out.
enum PortPool {
    static let range = 4100..<4900

    static func allocate(_ names: [String], taken: Set<Int> = [], isFree: (Int) -> Bool = PortPool.isFree) -> [String: Int] {
        var result: [String: Int] = [:], used = taken
        var candidate = range.lowerBound
        for name in names {
            while candidate < range.upperBound && (used.contains(candidate) || !isFree(candidate)) { candidate += 1 }
            guard candidate < range.upperBound else { break }
            result[name] = candidate; used.insert(candidate); candidate += 1
        }
        return result
    }

    static func isFree(_ port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(UInt16(port).bigEndian)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 }
        }
    }
}
