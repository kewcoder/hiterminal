import Foundation

/// A named tunnel on the Cloudflare account that `cloudflared tunnel login` connected.
struct CloudflareTunnel: Decodable, Equatable {
    struct Connection: Decodable, Equatable {
        let clientID: String?
        let colo: String?
        enum CodingKeys: String, CodingKey { case clientID = "client_id", colo = "colo_name" }
    }
    let id: String
    let name: String
    let connections: [Connection]?

    /// Machines running this tunnel now. Each one keeps several connections to Cloudflare.
    var connectors: Int { Set((connections ?? []).map { $0.clientID ?? $0.colo ?? "" }).count }
}

/// Drives the `cloudflared` command line. Hiterminal reads the tunnel list and runs tunnels; it never reads
/// the account certificate or a tunnel's credentials file, only checks that they exist.
struct Cloudflared {
    let executable: String

    init?(executable: String? = Self.find()) {
        guard let executable else { return nil }
        self.executable = executable
    }

    static func find() -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let paths = (ProcessInfo.processInfo.environment["PATH"] ?? "").components(separatedBy: ":")
        let candidates = [UserDefaults.standard.string(forKey: "cloudflaredExecutable")].compactMap { $0 }
            + ["/opt/homebrew/bin/cloudflared", "/usr/local/bin/cloudflared",
               home + "/Library/Application Support/io.yerd.Yerd/bin/cloudflared"]
            + paths.filter { $0.hasPrefix("/") }.map { $0 + "/cloudflared" }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static var folder: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".cloudflared") }

    /// `cloudflared tunnel login` writes this certificate; listing and creating tunnels need it.
    static var isLoggedIn: Bool {
        let path = ProcessInfo.processInfo.environment["TUNNEL_ORIGIN_CERT"] ?? folder.appendingPathComponent("cert.pem").path
        return FileManager.default.fileExists(atPath: path)
    }

    /// The credentials file a tunnel needs to run on this Mac, written when the tunnel was created here.
    static func credentials(for id: String) -> URL? {
        let file = folder.appendingPathComponent(id + ".json")
        return FileManager.default.fileExists(atPath: file.path) ? file : nil
    }

    func version() -> String? {
        guard let data = try? run(["--version"]) else { return nil }
        let text = String(decoding: data, as: UTF8.self)
        return text.components(separatedBy: " ").dropFirst(2).first
    }

    func tunnels() throws -> [CloudflareTunnel] {
        try Self.parseTunnels(run(["tunnel", "list", "--output", "json"]))
    }

    static func parseTunnels(_ data: Data) throws -> [CloudflareTunnel] {
        // cloudflared can print a log line before the JSON.
        guard let start = data.firstIndex(of: UInt8(ascii: "[")) else { return [] }
        return try JSONDecoder().decode([CloudflareTunnel].self, from: data[start...])
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    func create(_ name: String) throws { _ = try run(["tunnel", "create", name]) }

    func validate(config: URL) throws { _ = try run(["tunnel", "--config", config.path, "ingress", "validate"]) }

    func run(_ arguments: [String]) throws -> Data {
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
            let lines = String(decoding: stderr.data.isEmpty ? data : stderr.data, as: UTF8.self)
                .components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            let text = lines.last { $0.contains("ERR") || $0.lowercased().contains("error") } ?? lines.last ?? ""
            throw WorkspaceError("cloudflared \(arguments.prefix(2).joined(separator: " ")): "
                                 + (text.isEmpty ? "exit \(task.terminationStatus)" : text))
        }
        return data
    }
}

/// One Yerd site or proxy a worktree shares through the tunnel: its local domains, `*.` wildcards included.
struct TunnelSite: Equatable {
    var domains: [String]
    var secure: Bool
    /// Whether the site is served at the tunnel domain itself rather than under one label of it.
    var apex = false
}

/// Maps public hostnames on a tunnel domain to the local Yerd hosts of the connected worktrees.
///
/// Every local host gets one label under the public domain, so Cloudflare's free certificate for `*.domain`
/// covers it: `dashboard.hitpay-feat-a.test` is served at `dashboard--hitpay-feat-a.example.com`.
struct TunnelMap: Equatable {
    var domain: String
    var tld: String
    var sites: [TunnelSite] = []

    static let separator = "--"

    /// The local domain served at the tunnel domain itself, from the first site marked `apex`. Its subdomains
    /// then sit directly under the tunnel domain: `api.hitpay-feat-a.test` is `api.example.com`. That keeps apps
    /// working that build hosts as `sub + "." + domain` from a domain baked into their JavaScript.
    var apex: String? {
        guard let site = sites.first(where: \.apex) else { return nil }
        return site.domains.map { ($0.hasPrefix("*.") ? String($0.dropFirst(2)) : $0).lowercased() }
            .first { $0.hasSuffix("." + tld) && !$0.contains(Self.separator) }
    }

    /// The public host for a local host under the Yerd TLD, or nil when the label would not be valid.
    func publicHost(for local: String) -> String? {
        let host = local.lowercased()
        guard !domain.isEmpty, host.hasSuffix("." + tld), !host.contains(Self.separator) else { return nil }
        if let apex {
            if host == apex { return domain }
            if host.hasSuffix("." + apex) {
                let label = host.dropLast(apex.count + 1)
                if !label.isEmpty, !label.contains("."), label.count <= 63 { return label + "." + domain }
            }
        }
        let label = host.dropLast(tld.count + 1).replacingOccurrences(of: ".", with: Self.separator)
        guard !label.isEmpty, label.count <= 63, !label.hasPrefix("-"), !label.hasSuffix("-") else { return nil }
        return label + "." + domain
    }

    /// The local host for a public host, whether or not a connected site serves it.
    func localHost(for name: String) -> String? {
        let host = name.lowercased()
        guard !domain.isEmpty, host.hasSuffix("." + domain) else { return nil }
        let label = host.dropLast(domain.count + 1)
        guard !label.isEmpty, !label.contains("."), !label.hasPrefix("-"), !label.hasSuffix("-") else { return nil }
        return label.replacingOccurrences(of: Self.separator, with: ".") + "." + tld
    }

    /// The connected site that serves a local host, matching exact domains and single-label wildcards like Yerd.
    func site(serving local: String) -> TunnelSite? {
        let host = local.lowercased()
        return sites.first { $0.domains.contains { Self.matches(host, $0.lowercased()) } }
    }

    static func matches(_ host: String, _ pattern: String) -> Bool {
        guard pattern.hasPrefix("*.") else { return host == pattern }
        let base = pattern.dropFirst(2)
        guard host.hasSuffix("." + base) else { return false }
        return !host.dropLast(base.count + 1).contains(".")
    }

    /// Where a request for the public host `name` goes: the local host and whether Yerd serves it over HTTPS.
    /// A site's own name comes first, so `studio-feat-a.example.com` still reaches `studio-feat-a.test` while
    /// another worktree is at the apex; other names fall to the apex site.
    func route(_ name: String) -> (host: String, secure: Bool)? {
        if let local = localHost(for: name), let site = site(serving: local) { return (local, site.secure) }
        guard let local = apexHost(for: name), let site = site(serving: local) else { return nil }
        return (local, site.secure)
    }

    /// The apex site's local host for a public host: the tunnel domain itself, or one label under it.
    private func apexHost(for name: String) -> String? {
        let host = name.lowercased()
        guard let apex, !domain.isEmpty else { return nil }
        if host == domain { return apex }
        guard host.hasSuffix("." + domain) else { return nil }
        let label = host.dropLast(domain.count + 1)
        guard !label.isEmpty, !label.contains("."), !label.contains(Self.separator) else { return nil }
        return label + "." + apex
    }

    /// The public addresses of a worktree's sites; wildcards show as `*--name.domain`.
    func publicURLs(for sites: [TunnelSite]) -> [String] {
        sites.flatMap { site in
            site.domains.compactMap { domain -> String? in
                if domain.hasPrefix("*.") {
                    return publicHost(for: "x." + domain.dropFirst(2)).map { "https://*" + $0.dropFirst(1) }
                }
                return publicHost(for: domain).map { "https://" + $0 }
            }
        }
    }

    // MARK: Rewriting

    /// Replaces the connected sites' local hosts with their public hosts, and `http://` with `https://` before them,
    /// because the tunnel always serves HTTPS.
    func toPublic(_ text: String) -> String {
        let bases = Set(sites.flatMap { $0.domains.map { $0.hasPrefix("*.") ? String($0.dropFirst(2)) : $0 } })
        guard !bases.isEmpty, !domain.isEmpty else { return text }
        let alternatives = bases.sorted { $0.count > $1.count }.map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|")
        let pattern = #"(https?:(?:\\?/){2})?((?:[A-Za-z0-9-]+\.)*(?:"# + alternatives + #"))(?![A-Za-z0-9-])"#
        return replace(text, pattern: pattern, lookbehindBlocked: true) { scheme, host in
            guard self.site(serving: host) != nil || host.lowercased() == self.apex,
                  let mapped = self.publicHost(for: host) else { return nil }
            return (scheme.map { $0.replacingOccurrences(of: "http:", with: "https:") } ?? "") + mapped
        }
    }

    /// Replaces public hosts with local ones, for request headers such as `Origin` and `Referer`.
    func toLocal(_ text: String) -> String {
        guard !domain.isEmpty else { return text }
        let pattern = #"(https?:(?:\\?/){2})?((?:[A-Za-z0-9-]+\.)?"# + NSRegularExpression.escapedPattern(for: domain) + #")(?![A-Za-z0-9-])"#
        return replace(text, pattern: pattern, lookbehindBlocked: true) { scheme, host in
            guard let route = self.route(host) else { return nil }
            let rewritten = scheme.map { route.secure ? $0 : $0.replacingOccurrences(of: "https:", with: "http:") } ?? ""
            return rewritten + route.host
        }
    }

    private func replace(_ text: String, pattern: String, lookbehindBlocked: Bool,
                         _ transform: (String?, String) -> String?) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return text }
        let source = text as NSString
        var output = "", cursor = 0
        for match in regex.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            let hostRange = match.range(at: 2)
            // A host directly after a letter, digit, dot or hyphen is part of a longer name; after @ it is an email.
            if lookbehindBlocked, hostRange.location > 0, match.range(at: 1).location == NSNotFound {
                let previous = source.character(at: hostRange.location - 1)
                if let scalar = Unicode.Scalar(previous), CharacterSet(charactersIn: ".-@").contains(scalar)
                    || CharacterSet.alphanumerics.contains(scalar) { continue }
            }
            let scheme = match.range(at: 1).location == NSNotFound ? nil : source.substring(with: match.range(at: 1))
            guard let replacement = transform(scheme, source.substring(with: hostRange)) else { continue }
            output += source.substring(with: NSRange(location: cursor, length: match.range.location - cursor)) + replacement
            cursor = match.range.location + match.range.length
        }
        return cursor == 0 ? text : output + source.substring(from: cursor)
    }

    /// A cookie scoped to a connected site's domain is scoped to the tunnel domain instead, so the site and its
    /// subdomains, which become sibling hosts there, still share it.
    func cookieToPublic(_ value: String) -> String {
        let parts = value.components(separatedBy: ";")
        let mapped = parts.map { part -> String in
            let trimmed = part.trimmingCharacters(in: .whitespaces)
            guard trimmed.lowercased().hasPrefix("domain=") else { return part }
            let host = trimmed.dropFirst(7).trimmingCharacters(in: CharacterSet(charactersIn: ". "))
            let local = host.lowercased()
            guard sites.contains(where: { $0.domains.contains { d in
                let base = d.hasPrefix("*.") ? String(d.dropFirst(2)) : d
                return local == base.lowercased() || Self.matches(local, d.lowercased())
            } }) else { return part }
            return " Domain=" + domain
        }
        return mapped.joined(separator: ";")
    }
}

/// HTTP/1.1 message heads, as the tunnel proxy reads and rewrites them.
struct HTTPHead: Equatable {
    var startLine: String
    var fields: [(name: String, value: String)]

    static func == (a: HTTPHead, b: HTTPHead) -> Bool {
        a.startLine == b.startLine && a.fields.map { $0.name + ":" + $0.value } == b.fields.map { $0.name + ":" + $0.value }
    }

    /// Parses a head that ends with an empty line; `data` holds the head without that line.
    init?(_ data: Data) {
        let lines = String(decoding: data, as: UTF8.self).components(separatedBy: "\r\n")
        guard let first = lines.first, !first.isEmpty else { return nil }
        startLine = first
        fields = lines.dropFirst().compactMap { line in
            guard let colon = line.firstIndex(of: ":") else { return nil }
            return (String(line[..<colon]), line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces))
        }
    }

    func value(_ name: String) -> String? { fields.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value }
    mutating func remove(_ name: String) { fields.removeAll { $0.name.caseInsensitiveCompare(name) == .orderedSame } }
    mutating func set(_ name: String, _ value: String) { remove(name); fields.append((name, value)) }

    var data: Data { Data((([startLine] + fields.map { "\($0.name): \($0.value)" }).joined(separator: "\r\n") + "\r\n\r\n").utf8) }

    var status: Int? {
        let parts = startLine.split(separator: " ")
        return parts.count >= 2 && startLine.hasPrefix("HTTP/") ? Int(parts[1]) : nil
    }

    var isUpgrade: Bool { value("Upgrade") != nil && (value("Connection") ?? "").lowercased().contains("upgrade") }

    /// Where the head ends in `buffer`: the offset just after the empty line.
    static func end(in buffer: Data) -> Int? {
        guard let range = buffer.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        return range.upperBound - buffer.startIndex
    }

    /// Rewrites a request from the tunnel for the local Yerd host: one request per connection, an unencoded
    /// response body so it can be rewritten, and local hosts in `Origin` and `Referer`.
    static func localRequest(_ head: HTTPHead, host: String, map: TunnelMap) -> HTTPHead {
        var head = head
        let upgrade = head.isUpgrade
        head.set("Host", host)
        for name in ["Origin", "Referer"] { if let value = head.value(name) { head.set(name, map.toLocal(value)) } }
        head.remove("Expect")
        if !upgrade { head.remove("Accept-Encoding"); head.set("Connection", "close"); head.remove("Keep-Alive") }
        if head.value("X-Forwarded-Proto") == nil { head.set("X-Forwarded-Proto", "https") }
        return head
    }

    /// Rewrites a response head for the public hosts: redirects, cookies, CORS and other host-bearing fields.
    static func publicResponse(_ head: HTTPHead, map: TunnelMap) -> HTTPHead {
        var head = head
        head.fields = head.fields.map { field in
            let name = field.name.lowercased()
            if name == "set-cookie" { return (field.name, map.toPublic(map.cookieToPublic(field.value))) }
            if ["location", "content-location", "refresh", "link", "access-control-allow-origin",
                "content-security-policy", "content-security-policy-report-only"].contains(name) {
                return (field.name, map.toPublic(field.value))
            }
            return field
        }
        return head
    }

    /// Whether the proxy rewrites hosts in this response body: unencoded text up to 16 MB.
    var hasRewritableBody: Bool {
        if let encoding = value("Content-Encoding"), encoding.lowercased() != "identity" { return false }
        if let length = value("Content-Length").flatMap(Int.init), length > 16 * 1024 * 1024 { return false }
        guard let type = value("Content-Type")?.lowercased() else { return false }
        return type.hasPrefix("text/") || type.contains("json") || type.contains("javascript") || type.contains("xml")
            || type.contains("x-www-form-urlencoded")
    }

    /// Decodes a chunked body that has arrived in full. Returns nil when it is incomplete or malformed.
    static func dechunk(_ data: Data) -> Data? {
        var output = Data(), index = data.startIndex
        let crlf = Data("\r\n".utf8)
        while true {
            guard let lineEnd = data.range(of: crlf, in: index..<data.endIndex) else { return nil }
            let sizeText = String(decoding: data[index..<lineEnd.lowerBound], as: UTF8.self)
                .split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
            guard let size = Int(sizeText, radix: 16) else { return nil }
            index = lineEnd.upperBound
            if size == 0 { return output }
            guard data.distance(from: index, to: data.endIndex) >= size + 2 else { return nil }
            let end = data.index(index, offsetBy: size)
            output.append(data[index..<end])
            index = data.index(end, offsetBy: 2)
        }
    }
}

/// The rule Hiterminal adds to a tunnel and the rules it keeps from the person's own `~/.cloudflared/config.yml`.
enum TunnelConfig {
    struct Rule: Equatable {
        var hostname: String?
        var path: String?
        var service: String?
        /// The rule as written, without the list indentation.
        var lines: [String]
    }

    /// The ingress rules of `yaml` when it configures this tunnel (by ID or name), without its catch-all rule.
    static func userRules(_ yaml: String, tunnel: CloudflareTunnel) -> [Rule] {
        let lines = yaml.components(separatedBy: .newlines)
        let named = lines.first { $0.hasPrefix("tunnel:") }.map { unquote($0.dropFirst(7)) }
        guard let named, named == tunnel.id || named == tunnel.name else { return [] }
        guard let start = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "ingress:" && !$0.hasPrefix(" ") })
        else { return [] }
        var rules: [Rule] = [], indent: Int?
        for line in lines[(start + 1)...] {
            if line.trimmingCharacters(in: .whitespaces).isEmpty || line.trimmingCharacters(in: .whitespaces).hasPrefix("#") { continue }
            let leading = line.prefix { $0 == " " }.count
            let body = line.dropFirst(leading)
            if leading == 0 && !body.hasPrefix("-") { break }
            if body.hasPrefix("- ") && (indent == nil || leading == indent) {
                indent = leading
                rules.append(Rule(lines: [String(line.dropFirst(leading))]))
            } else if !rules.isEmpty, let indent, leading > indent {
                rules[rules.count - 1].lines.append(String(line.dropFirst(indent)))
            } else { break }
        }
        return rules.map { rule in
            var rule = rule
            for line in rule.lines {
                let text = line.hasPrefix("- ") ? String(line.dropFirst(2)) : line.trimmingCharacters(in: .whitespaces)
                if text.hasPrefix("hostname:"), rule.hostname == nil { rule.hostname = unquote(text.dropFirst(9)) }
                if text.hasPrefix("path:"), rule.path == nil { rule.path = unquote(text.dropFirst(5)) }
                if text.hasPrefix("service:"), rule.service == nil { rule.service = unquote(text.dropFirst(8)) }
            }
            return rule
        }.filter { $0.hostname != nil || $0.path != nil }
    }

    /// The config Hiterminal runs: the person's rules in order, with `*.domain` sent to the local proxy. A rule of
    /// theirs for `*.domain` takes that place, and the proxy forwards the hosts no worktree serves to its service.
    /// With `apex`, the domain itself goes to the proxy too, unless one of their rules already names it.
    static func make(tunnel: String, credentials: String, domain: String, proxyPort: Int,
                     userRules: [Rule], apex: Bool = false) -> (yaml: String, fallback: String?) {
        let wildcard = "*." + domain
        var ours = ["- hostname: \"\(wildcard)\"", "  service: http://127.0.0.1:\(proxyPort)"]
        if apex && !userRules.contains(where: { $0.hostname?.lowercased() == domain.lowercased() }) {
            ours = ["- hostname: \(domain)", "  service: http://127.0.0.1:\(proxyPort)"] + ours
        }
        var body: [String] = [], placed = false, fallback: String?
        for rule in userRules {
            if rule.hostname?.lowercased() == wildcard.lowercased() && rule.path == nil {
                if !placed { body += ours; placed = true }
                fallback = rule.service
                continue
            }
            body += rule.lines
        }
        if !placed { body += ours }
        body.append("- service: http_status:404")
        let yaml = """
        # Written by Hiterminal. Edit ~/.cloudflared/config.yml instead; Hiterminal copies its rules here.
        tunnel: \(tunnel)
        credentials-file: \(quote(credentials))
        ingress:
        \(body.map { "  " + $0 }.joined(separator: "\n"))

        """
        return (yaml, fallback)
    }

    static func unquote<S: StringProtocol>(_ value: S) -> String {
        var text = value.trimmingCharacters(in: .whitespaces)
        if let hash = text.range(of: " #") { text = String(text[..<hash.lowerBound]).trimmingCharacters(in: .whitespaces) }
        if text.count >= 2, let first = text.first, first == "\"" || first == "'", text.last == first {
            text = String(text.dropFirst().dropLast())
        }
        return text
    }

    static func quote(_ value: String) -> String { "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\"" }
}
