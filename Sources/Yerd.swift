import Foundation

struct YerdSite: Codable, Equatable {
    let name: String
    let documentRoot: String
    let php: String?
    let secure: Bool
    let kind: String

    enum CodingKeys: String, CodingKey { case name, php, secure, kind, documentRoot = "document_root" }
}

struct YerdDomains: Codable, Equatable {
    let name: String
    let primary: String?
    let domains: [String]
}

struct YerdProxyRule: Codable, Equatable {
    let site: String
    let prefix: String
    let target: String
}

struct YerdProxy: Codable, Equatable {
    let name: String
    let target: String
    let secure: Bool?
    var domains: [String]? = nil
}

/// What Hiterminal shows for one Yerd site.
struct YerdSiteInfo: Equatable {
    let site: YerdSite
    let primary: String
    let domains: [String]
    let upstream: String?

    var url: String { (site.secure ? "https://" : "http://") + primary }
}

struct YerdSnapshot: Equatable {
    var running: Bool
    var sites: [YerdSiteInfo]
    var proxies: [YerdProxy]
    var tld: String
}

/// Drives the `yerd` command line with `--json`. Yerd stays a separate app; Hiterminal only calls its CLI.
struct YerdClient {
    typealias Runner = ([String]) throws -> Data
    let run: Runner

    init(run: @escaping Runner) { self.run = run }

    init?(executable: String? = Self.executable()) {
        guard let executable else { return nil }
        run = { arguments in try Self.call(executable, arguments) }
    }

    static func executable() -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let paths = (ProcessInfo.processInfo.environment["PATH"] ?? "").components(separatedBy: ":")
        let candidates = [UserDefaults.standard.string(forKey: "yerdExecutable")].compactMap { $0 }
            + ["/Applications/Yerd.app/Contents/MacOS/yerd", home + "/Library/Application Support/io.yerd.Yerd/bin/yerd",
               home + "/.yerd/bin/yerd"]
            + paths.filter { $0.hasPrefix("/") }.map { $0 + "/yerd" }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static func call(_ executable: String, _ arguments: [String]) throws -> Data {
        let task = Process(), output = Pipe(), errors = Pipe()
        task.executableURL = URL(fileURLWithPath: executable)
        task.arguments = arguments
        task.standardOutput = output; task.standardError = errors
        task.standardInput = FileHandle.nullDevice
        try task.run()
        final class Box: @unchecked Sendable { var data = Data() }
        let stderr = Box(), group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async { stderr.data = errors.fileHandleForReading.readDataToEndOfFile(); group.leave() }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit(); group.wait()
        guard task.terminationStatus == 0 else {
            let text = String(decoding: stderr.data.isEmpty ? data : stderr.data, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw WorkspaceError("yerd \(arguments.prefix(2).joined(separator: " ")): " + (text.isEmpty ? "exit \(task.terminationStatus)" : text))
        }
        return data
    }

    private func json<T: Decodable>(_ type: T.Type, _ arguments: [String]) throws -> T {
        try JSONDecoder().decode(T.self, from: run(arguments + ["--json"]))
    }

    func snapshot() throws -> YerdSnapshot {
        struct Sites: Decodable { let sites: [YerdSite] }
        struct Domains: Decodable { let domains: [YerdDomains] }
        struct Proxies: Decodable { let proxies: [YerdProxy]?; let rules: [YerdProxyRule]? }
        struct Status: Decodable {
            struct Report: Decodable { let tld: String?; let daemonPid: Int?
                enum CodingKeys: String, CodingKey { case tld, daemonPid = "daemon_pid" } }
            let report: Report?
        }
        let status = try? json(Status.self, ["status"])
        let sites = try json(Sites.self, ["sites"]).sites
        let domains = (try? json(Domains.self, ["domain", "list"]).domains) ?? []
        let proxies = (try? json(Proxies.self, ["proxy", "list"])) ?? Proxies(proxies: [], rules: [])
        let tld = status?.report?.tld ?? "test"
        let byName = Dictionary(domains.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        let rules = Dictionary((proxies.rules ?? []).filter { $0.prefix == "/" }.map { ($0.site, $0.target) },
                               uniquingKeysWith: { first, _ in first })
        let infos = sites.sorted { $0.name < $1.name }.map { site in
            YerdSiteInfo(site: site, primary: byName[site.name]?.primary ?? "\(site.name).\(tld)",
                         domains: byName[site.name]?.domains ?? ["\(site.name).\(tld)"], upstream: rules[site.name])
        }
        return YerdSnapshot(running: status?.report?.daemonPid != nil, sites: infos, proxies: proxies.proxies ?? [], tld: tld)
    }

    func link(_ name: String, path: String) throws { _ = try run(["link", name, path]) }
    func unlink(_ name: String) throws { _ = try run(["unlink", name]) }
    /// Adds a domain to a site or proxy. Config domains leave out the TLD; the CLI needs it.
    func addDomain(_ site: String, _ domain: String, tld: String = "test") throws {
        _ = try run(["domain", "add", site, domain.hasSuffix("." + tld) ? domain : domain + "." + tld])
    }
    func usePHP(_ site: String, _ version: String) throws { _ = try run(["use", site, version]) }
    func secure(_ site: String) throws { _ = try run(["secure", site]) }
    func addProxy(_ name: String, target: String) throws { _ = try run(["proxy", "add", name, target]) }
    func removeProxy(_ name: String) throws { _ = try run(["proxy", "remove", name]) }
}
