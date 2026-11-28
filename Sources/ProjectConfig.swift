import Foundation

/// The values a `hiterminal.toml` file can hold. Hiterminal reads a small subset of TOML: tables, dotted and quoted
/// table names, strings, integers, booleans, arrays (which may span lines) and inline tables.
indirect enum TOMLValue: Equatable {
    case string(String), integer(Int), bool(Bool), array([TOMLValue]), table([String: TOMLValue])

    var string: String? { if case .string(let value) = self { return value }; return nil }
    var integer: Int? { if case .integer(let value) = self { return value }; return nil }
    var bool: Bool? { if case .bool(let value) = self { return value }; return nil }
    var table: [String: TOMLValue]? { if case .table(let value) = self { return value }; return nil }
    var strings: [String]? {
        if case .array(let items) = self { return items.compactMap(\.string) }
        if case .string(let value) = self { return [value] }
        return nil
    }
}

enum TOML {
    static func parse(_ text: String) throws -> [String: TOMLValue] {
        var root: [String: TOMLValue] = [:]
        var path: [String] = []
        var pending = "", startLine = 0
        for (index, raw) in text.components(separatedBy: .newlines).enumerated() {
            let line = pending.isEmpty ? stripComment(raw) : pending + "\n" + stripComment(raw)
            if pending.isEmpty { startLine = index + 1 }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { pending = ""; continue }
            if !balanced(trimmed) { pending = line; continue }
            pending = ""
            if trimmed.hasPrefix("[") {
                guard trimmed.hasSuffix("]"), !trimmed.hasPrefix("[[") else {
                    throw WorkspaceError("hiterminal.toml line \(startLine): arrays of tables are not supported.")
                }
                path = try keyPath(String(trimmed.dropFirst().dropLast()), line: startLine)
                try insert(.table([:]), at: path, into: &root, replace: false, line: startLine)
                continue
            }
            guard let equals = topLevelIndex(of: "=", in: trimmed) else {
                throw WorkspaceError("hiterminal.toml line \(startLine): expected key = value.")
            }
            let key = try keyPath(String(trimmed[..<equals]), line: startLine)
            var scanner = Scanner(String(trimmed[trimmed.index(after: equals)...]), line: startLine)
            let value = try scanner.value()
            scanner.skipSpace()
            guard scanner.atEnd else { throw WorkspaceError("hiterminal.toml line \(startLine): unexpected text after the value.") }
            try insert(value, at: path + key, into: &root, replace: true, line: startLine)
        }
        if !pending.isEmpty { throw WorkspaceError("hiterminal.toml line \(startLine): an array or table is not closed.") }
        return root
    }

    private static func stripComment(_ line: String) -> String {
        var quote: Character?
        var previous: Character = " "
        for (offset, char) in line.enumerated() {
            if let open = quote {
                if char == open && !(open == "\"" && previous == "\\") { quote = nil }
            } else if char == "\"" || char == "'" {
                quote = char
            } else if char == "#" {
                return String(line.prefix(offset))
            }
            previous = previous == "\\" && char == "\\" ? " " : char
        }
        return line
    }

    private static func balanced(_ text: String) -> Bool {
        var depth = 0, quote: Character?, previous: Character = " "
        for char in text {
            if let open = quote {
                if char == open && !(open == "\"" && previous == "\\") { quote = nil }
            } else if char == "\"" || char == "'" { quote = char }
            else if char == "[" || char == "{" { depth += 1 }
            else if char == "]" || char == "}" { depth -= 1 }
            previous = previous == "\\" && char == "\\" ? " " : char
        }
        // A table header line such as [site.app] is balanced by itself.
        return depth <= 0
    }

    private static func topLevelIndex(of target: Character, in text: String) -> String.Index? {
        var quote: Character?
        for index in text.indices {
            let char = text[index]
            if let open = quote { if char == open { quote = nil } }
            else if char == "\"" || char == "'" { quote = char }
            else if char == target { return index }
        }
        return nil
    }

    static func keyPath(_ text: String, line: Int) throws -> [String] {
        var keys: [String] = [], scanner = Scanner(text, line: line)
        while true {
            scanner.skipSpace()
            keys.append(try scanner.key())
            scanner.skipSpace()
            if scanner.atEnd { return keys }
            guard scanner.consume(".") else { throw WorkspaceError("hiterminal.toml line \(line): invalid key \(text).") }
        }
    }

    private static func insert(_ value: TOMLValue, at path: [String], into table: inout [String: TOMLValue],
                               replace: Bool, line: Int) throws {
        guard let first = path.first else { return }
        if path.count == 1 {
            if case .table = value, !replace, table[first]?.table != nil { return }
            if table[first] != nil, replace || table[first]?.table == nil {
                throw WorkspaceError("hiterminal.toml line \(line): \(first) is defined twice.")
            }
            table[first] = value
            return
        }
        var child = table[first]?.table ?? [:]
        if table[first] != nil && table[first]?.table == nil {
            throw WorkspaceError("hiterminal.toml line \(line): \(first) is not a table.")
        }
        try insert(value, at: Array(path.dropFirst()), into: &child, replace: replace, line: line)
        table[first] = .table(child)
    }

    private struct Scanner {
        let chars: [Character], line: Int
        var position = 0
        init(_ text: String, line: Int) { chars = Array(text); self.line = line }
        var atEnd: Bool { position >= chars.count }
        mutating func skipSpace() { while !atEnd, chars[position].isWhitespace { position += 1 } }
        mutating func consume(_ char: Character) -> Bool {
            guard !atEnd, chars[position] == char else { return false }
            position += 1; return true
        }
        func fail(_ message: String) -> WorkspaceError { WorkspaceError("hiterminal.toml line \(line): \(message)") }

        mutating func key() throws -> String {
            guard !atEnd else { throw fail("missing key.") }
            if chars[position] == "\"" || chars[position] == "'" { return try quoted() }
            let start = position
            while !atEnd, chars[position].isLetter || chars[position].isNumber || chars[position] == "_" || chars[position] == "-" {
                position += 1
            }
            guard position > start else { throw fail("invalid key.") }
            return String(chars[start..<position])
        }

        mutating func quoted() throws -> String {
            let open = chars[position]; position += 1
            var result = ""
            while !atEnd {
                let char = chars[position]; position += 1
                if char == open { return result }
                if open == "\"" && char == "\\" {
                    guard !atEnd else { break }
                    let escaped = chars[position]; position += 1
                    switch escaped {
                    case "n": result.append("\n")
                    case "t": result.append("\t")
                    case "\"": result.append("\"")
                    case "\\": result.append("\\")
                    default: throw fail("unsupported escape \\\(escaped).")
                    }
                } else {
                    result.append(char)
                }
            }
            throw fail("a string is not closed.")
        }

        mutating func value() throws -> TOMLValue {
            skipSpace()
            guard !atEnd else { throw fail("missing value.") }
            switch chars[position] {
            case "\"", "'": return .string(try quoted())
            case "[":
                position += 1
                var items: [TOMLValue] = []
                while true {
                    skipSpace()
                    if consume("]") { return .array(items) }
                    items.append(try value())
                    skipSpace()
                    if consume(",") { continue }
                    skipSpace()
                    guard consume("]") else { throw fail("expected , or ] in an array.") }
                    return .array(items)
                }
            case "{":
                position += 1
                var table: [String: TOMLValue] = [:]
                while true {
                    skipSpace()
                    if consume("}") { return .table(table) }
                    let name = try key()
                    skipSpace()
                    guard consume("=") else { throw fail("expected = in an inline table.") }
                    table[name] = try value()
                    skipSpace()
                    if consume(",") { continue }
                    skipSpace()
                    guard consume("}") else { throw fail("expected , or } in an inline table.") }
                    return .table(table)
                }
            default:
                let start = position
                while !atEnd, !",]}".contains(chars[position]), !chars[position].isWhitespace { position += 1 }
                let word = String(chars[start..<position])
                if word == "true" { return .bool(true) }
                if word == "false" { return .bool(false) }
                if let number = Int(word.replacingOccurrences(of: "_", with: "")) { return .integer(number) }
                throw fail("unsupported value \(word).")
            }
        }
    }
}

/// `hiterminal.toml` at the root of a repository's main checkout. It tells Hiterminal how to give each worktree its
/// own environment: a domain, its `.env` values, the folders to clone from the main checkout, its Yerd sites and the
/// processes to run.
struct ProjectConfig: Equatable {
    struct Site: Equatable {
        var key: String
        /// The Yerd site name in a worktree, such as `{domain}`.
        var name: String
        /// The folder to serve, relative to the worktree root.
        var path: String
        var php: String?
        /// Extra domains without the TLD, such as `*.{domain}`.
        var domains: [String]
    }

    struct Process: Equatable {
        var name: String
        var run: String
        var cwd: String
        /// A fixed port. Without one, each worktree gets a free port in `{port}`.
        var port: Int?
        /// A domain without the TLD that Yerd proxies to the process, such as `api-{domain}` or `*.{domain}-api`.
        var proxy: String?
        /// A path checked over HTTP on the process port, such as `/health`.
        var health: String?
        var env: [String: String]
        var autostart: Bool
        var restart: Bool
        var dependsOn: [String]
    }

    struct Database: Equatable {
        /// The database name for a worktree that uses its own database, such as `app_{worktree_}`.
        var name: String
        var create: String?
        var setup: String?
        var drop: String?
        /// `.env` values per file that only apply with its own database, usually `DB_DATABASE = "{database}"`.
        var env: [String: [String: String]]
    }

    /// The base domain of a worktree without the TLD, such as `app-{worktree}`.
    var domain: String
    var copy: [String]
    var clone: [String]
    var setup: [String]
    /// `.env` values per file, relative to the worktree root.
    var env: [String: [String: String]]
    var sites: [Site]
    var processes: [Process]
    var database: Database?
    var idleMinutes: Int

    static let fileName = "hiterminal.toml"

    init(text: String) throws {
        let root = try TOML.parse(text)
        let worktree = root["worktree"]?.table ?? [:]
        domain = worktree["domain"]?.string ?? "{worktree}"
        copy = worktree["copy"]?.strings ?? []
        clone = worktree["clone"]?.strings ?? []
        setup = worktree["setup"]?.strings ?? []
        env = Self.envTables(worktree["env"])
        idleMinutes = worktree["idle_minutes"]?.integer ?? 30
        if let table = worktree["database"]?.table {
            database = Database(name: table["name"]?.string ?? "{worktree_}", create: table["create"]?.string,
                                setup: table["setup"]?.string, drop: table["drop"]?.string, env: Self.envTables(table["env"]))
        }
        sites = (root["site"]?.table ?? [:]).sorted { $0.key < $1.key }.compactMap { key, value in
            guard let table = value.table else { return nil }
            return Site(key: key, name: table["name"]?.string ?? "{domain}", path: table["path"]?.string ?? ".",
                        php: table["php"]?.string, domains: table["domains"]?.strings ?? [])
        }
        processes = try (root["process"]?.table ?? [:]).sorted { $0.key < $1.key }.compactMap { name, value in
            guard let table = value.table else { return nil }
            guard let run = table["run"]?.string, !run.isEmpty else {
                throw WorkspaceError("hiterminal.toml: process \(name) needs a run command.")
            }
            let env = (table["env"]?.table ?? [:]).compactMapValues { value -> String? in
                if let string = value.string { return string }
                if let number = value.integer { return String(number) }
                if let flag = value.bool { return flag ? "true" : "false" }
                return nil
            }
            return Process(name: name, run: run, cwd: table["cwd"]?.string ?? ".", port: table["port"]?.integer,
                           proxy: table["proxy"]?.string, health: table["health"]?.string, env: env,
                           autostart: table["autostart"]?.bool ?? true, restart: table["restart"]?.bool ?? true,
                           dependsOn: table["depends_on"]?.strings ?? [])
        }
        let names = Set(processes.map(\.name))
        for process in processes {
            for dependency in process.dependsOn where !names.contains(dependency) {
                throw WorkspaceError("hiterminal.toml: process \(process.name) depends on unknown process \(dependency).")
            }
        }
    }

    private static func envTables(_ value: TOMLValue?) -> [String: [String: String]] {
        (value?.table ?? [:]).compactMapValues { file in
            file.table?.compactMapValues { value -> String? in
                if let string = value.string { return string }
                if let number = value.integer { return String(number) }
                if let flag = value.bool { return flag ? "true" : "false" }
                return nil
            }
        }
    }

    /// Processes ordered so that each comes after the processes it depends on.
    var processesInStartOrder: [Process] {
        var ordered: [Process] = [], visiting = Set<String>(), done = Set<String>()
        let byName = Dictionary(uniqueKeysWithValues: processes.map { ($0.name, $0) })
        func visit(_ process: Process) {
            guard !done.contains(process.name), !visiting.contains(process.name) else { return }
            visiting.insert(process.name)
            for dependency in process.dependsOn { if let next = byName[dependency] { visit(next) } }
            visiting.remove(process.name); done.insert(process.name); ordered.append(process)
        }
        processes.forEach(visit)
        return ordered
    }

    /// The main checkout of the repository that holds `root`: the folder above the shared `.git` directory.
    static func mainCheckout(of root: URL) -> URL {
        guard let common = try? GitRepository.call(root, ["rev-parse", "--path-format=absolute", "--git-common-dir"]).line else {
            return root
        }
        let url = URL(fileURLWithPath: common, isDirectory: true).resolvingSymlinksInPath()
        return url.lastPathComponent == ".git" ? url.deletingLastPathComponent().standardizedFileURL : root
    }

    /// The config for a worktree, read from the main checkout so an uncommitted file applies to every worktree.
    static func load(for root: URL) throws -> (config: ProjectConfig, main: URL)? {
        let main = mainCheckout(of: root)
        for folder in [main, root] {
            let file = folder.appendingPathComponent(fileName)
            if FileManager.default.fileExists(atPath: file.path) {
                return (try ProjectConfig(text: String(contentsOf: file, encoding: .utf8)), main)
            }
        }
        return nil
    }
}

/// Fills `{worktree}`, `{worktree_}`, `{domain}`, `{database}`, `{port}` and `{port:name}` in config values.
struct TemplateContext {
    var worktree: String
    var domain: String = ""
    var database: String = ""
    var ports: [String: Int] = [:]
    var port: Int?
    var root: String = ""
    var main: String = ""

    init(worktree: String) { self.worktree = worktree }

    static func slug(_ name: String) -> String {
        var result = "", dash = false
        for scalar in name.lowercased().unicodeScalars {
            if scalar.isASCII && CharacterSet.alphanumerics.contains(scalar) { result.unicodeScalars.append(scalar); dash = false }
            else if !dash && !result.isEmpty { result.append("-"); dash = true }
        }
        while result.hasSuffix("-") { result.removeLast() }
        let short = String(result.prefix(40))
        let trimmed = short.hasSuffix("-") ? String(short.dropLast()) : short
        return trimmed.isEmpty ? "worktree" : trimmed
    }

    func render(_ template: String) -> String {
        var text = template
            .replacingOccurrences(of: "{worktree_}", with: worktree.replacingOccurrences(of: "-", with: "_"))
            .replacingOccurrences(of: "{worktree}", with: worktree)
            .replacingOccurrences(of: "{domain}", with: domain)
            .replacingOccurrences(of: "{database}", with: database)
            .replacingOccurrences(of: "{root}", with: root)
            .replacingOccurrences(of: "{main}", with: main)
        if let port { text = text.replacingOccurrences(of: "{port}", with: String(port)) }
        for (name, value) in ports { text = text.replacingOccurrences(of: "{port:\(name)}", with: String(value)) }
        return text
    }
}

/// Sets keys in a dotenv file while keeping every other line, comment and the file's line endings as they were.
enum EnvFile {
    static func merge(_ text: String, _ values: [String: String]) -> String {
        let newline = text.contains("\r\n") ? "\r\n" : "\n"
        var lines = text.isEmpty ? [] : text.components(separatedBy: newline)
        let hadFinalNewline = lines.last == ""
        if hadFinalNewline { lines.removeLast() }
        var remaining = values
        for index in lines.indices {
            let line = lines[index]
            let body = line.trimmingCharacters(in: .whitespaces)
            let assignment = body.hasPrefix("export ") ? String(body.dropFirst(7)) : body
            guard !assignment.hasPrefix("#"), let equals = assignment.firstIndex(of: "=") else { continue }
            let key = assignment[..<equals].trimmingCharacters(in: .whitespaces)
            if let value = remaining.removeValue(forKey: key) {
                lines[index] = (body.hasPrefix("export ") ? "export " : "") + key + "=" + quote(value)
            }
        }
        if !remaining.isEmpty {
            if !lines.isEmpty && lines.last?.isEmpty == false { lines.append("") }
            lines.append("# Set by Hiterminal for this worktree")
            for key in remaining.keys.sorted() { lines.append(key + "=" + quote(remaining[key]!)) }
        }
        return lines.joined(separator: newline) + newline
    }

    static func value(of key: String, in text: String) -> String? {
        for raw in text.components(separatedBy: .newlines) {
            var body = raw.trimmingCharacters(in: .whitespaces)
            if body.hasPrefix("export ") { body = String(body.dropFirst(7)) }
            guard !body.hasPrefix("#"), let equals = body.firstIndex(of: "="),
                  body[..<equals].trimmingCharacters(in: .whitespaces) == key else { continue }
            var value = body[body.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            if value.count >= 2, let first = value.first, first == value.last, first == "\"" || first == "'" {
                value = String(value.dropFirst().dropLast())
            }
            return value
        }
        return nil
    }

    private static func quote(_ value: String) -> String {
        guard value.contains(where: { " #\"'$`\\".contains($0) }) || value.isEmpty else { return value }
        return "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
}
