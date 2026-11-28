import Foundation

/// What Hiterminal set up for one worktree, kept so it can be torn down after the worktree is gone.
struct EnvironmentRecord: Codable, Equatable {
    var worktree: String
    var slug: String
    var domain: String
    var sites: [String]
    var proxies: [String] = []
    var ports: [String: Int] = [:]
    /// Yerd's top-level domain when the environment was set up. Records from before it was kept used `test`.
    var tld: String?
}

/// Gives a linked worktree its own environment, worked out from the main checkout's `.yerd.toml` files: copied
/// `.env` files on the worktree's domains, cloned dependency folders, and Yerd sites and proxies of its own.
/// The database stays shared.
struct WorktreeEnvironment {
    let root: URL
    let main: URL
    let plan: WorktreePlan
    let yerd: YerdClient
    var tld = "test"

    var isMainCheckout: Bool { root.standardizedFileURL.path == main.standardizedFileURL.path }

    /// Prepares files, Yerd sites and proxies. `ports` gives each process its port.
    func provision(ports: [String: Int], previous: EnvironmentRecord? = nil) throws -> EnvironmentRecord {
        guard !isMainCheckout else {
            throw WorkspaceError("The main checkout keeps its own setup. Open a linked worktree to give it an environment.")
        }
        guard !plan.isEmpty else {
            throw WorkspaceError("The main checkout has no .yerd.toml, so there is nothing to give this worktree.")
        }
        let fm = FileManager.default
        for path in plan.copy {
            let source = main.appendingPathComponent(path), target = root.appendingPathComponent(path)
            guard !fm.fileExists(atPath: target.path), fm.fileExists(atPath: source.path) else { continue }
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.copyItem(at: source, to: target)
        }
        for path in plan.clone {
            let source = main.appendingPathComponent(path), target = root.appendingPathComponent(path)
            guard !fm.fileExists(atPath: target.path), fm.fileExists(atPath: source.path) else { continue }
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Self.clone(source, to: target)
        }
        for path in plan.copy {
            try Self.rewrite(root.appendingPathComponent(path)) { EnvFile.swapDomains($0, plan.replacements) }
        }
        // An app may read its port from its own .env (APP_PORT=3100) rather than PORT.
        for process in plan.processes {
            guard let old = process.mainPort, let port = ports[process.name] else { continue }
            let file = root.appendingPathComponent(process.cwd).appendingPathComponent(".env")
            try Self.rewrite(file) { Self.swapPort($0, from: old, to: port) }
        }
        for name in previous?.sites ?? [] { try? yerd.unlink(name) }
        for name in previous?.proxies ?? [] { try? yerd.removeProxy(name) }
        var record = EnvironmentRecord(worktree: root.path, slug: plan.slug,
                                       domain: plan.sites.first?.name ?? plan.processes.first?.proxy ?? plan.slug,
                                       sites: [], ports: ports, tld: tld)
        for site in plan.sites {
            try yerd.link(site.name, path: site.path == "." ? root.path : root.appendingPathComponent(site.path).path)
            record.sites.append(site.name)
            if let php = site.php { try yerd.usePHP(site.name, php) }
            if site.secure { try yerd.secure(site.name) }
            for domain in site.domains { try yerd.addDomain(site.name, domain, tld: tld) }
        }
        for process in plan.processes {
            guard let port = ports[process.name] else { continue }
            try yerd.addProxy(process.proxy, target: "http://127.0.0.1:\(port)")
            record.proxies.append(process.proxy)
            if process.secure { try yerd.secure(process.proxy) }
            for domain in process.domains { try yerd.addDomain(process.proxy, domain, tld: tld) }
        }
        return record
    }

    /// Removes the record's Yerd sites and proxies. Files in the worktree stay.
    func teardown(_ record: EnvironmentRecord) -> [String] {
        var errors: [String] = []
        for site in record.sites { do { try yerd.unlink(site) } catch { errors.append(error.localizedDescription) } }
        for proxy in record.proxies { do { try yerd.removeProxy(proxy) } catch { errors.append(error.localizedDescription) } }
        return errors
    }

    static func swapPort(_ text: String, from old: Int, to new: Int) -> String {
        var values: [String: String] = [:]
        for raw in text.components(separatedBy: .newlines) {
            var body = raw.trimmingCharacters(in: .whitespaces)
            if body.hasPrefix("export ") { body = String(body.dropFirst(7)) }
            guard !body.hasPrefix("#"), let equals = body.firstIndex(of: "=") else { continue }
            let key = body[..<equals].trimmingCharacters(in: .whitespaces)
            if key.uppercased().hasSuffix("PORT"), EnvFile.value(of: key, in: raw) == String(old) { values[key] = String(new) }
        }
        return values.isEmpty ? text : EnvFile.merge(text, values)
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

    /// Rewrites a text file in place when its content changes, keeping its permissions.
    static func rewrite(_ url: URL, _ transform: (String) -> String) throws {
        guard let existing = try? String(contentsOf: url, encoding: .utf8) else { return }
        let updated = transform(existing)
        guard updated != existing else { return }
        let fm = FileManager.default
        let permissions = (try? fm.attributesOfItem(atPath: url.path)[.posixPermissions]) as? NSNumber
        try Data(updated.utf8).write(to: url, options: .atomic)
        if let permissions { try fm.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path) }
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
