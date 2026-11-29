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

/// One `.yerd.toml` in a repository's main checkout: how Yerd serves that folder.
struct YerdProjectFile: Equatable {
    /// The folder that holds the file, relative to the main checkout; empty for the root.
    var folder: String
    var name: String
    var php: String?
    var secure: Bool
    /// Extra domains without the TLD, as `.yerd.toml` writes them: `*.app`, `admin-app`.
    var domains: [String]
    /// The upstream of a `"/"` proxy rule: the folder is an app on a port rather than a PHP site.
    var proxy: String?

    static let fileName = ".yerd.toml"

    init(text: String, folder: String) throws {
        let root = try TOML.parse(text)
        self.folder = folder
        name = root["name"]?.string ?? (folder.isEmpty ? "site" : URL(fileURLWithPath: folder).lastPathComponent)
        php = root["php"]?.string
        secure = root["secure"]?.bool ?? true
        domains = root["domains"]?.strings ?? []
        proxy = root["proxy_rules"]?.table?["/"]?.string
    }
}

/// What a worktree gets, worked out from the `.yerd.toml` files of the main checkout. No other config is needed:
/// each Yerd site gets a copy named after the worktree, `.env` files are copied with the main domains swapped for
/// the worktree's, dependency folders are cloned, and each proxied app runs its `dev` script on a free port.
struct WorktreePlan: Equatable {
    struct Site: Equatable {
        var name: String
        var path: String
        var php: String?
        var secure: Bool
        var domains: [String]
    }

    struct Process: Equatable {
        /// The main checkout's Yerd name for the app, such as `app-api`.
        var name: String
        var run: String
        var cwd: String
        /// The worktree's Yerd proxy for the app, such as `app-api-feat-a`.
        var proxy: String
        var domains: [String]
        var secure: Bool
        /// The port the main checkout's app uses, from its proxy rule.
        var mainPort: Int?
    }

    var slug: String
    var sites: [Site]
    var processes: [Process]
    var copy: [String]
    var clone: [String]
    /// Main domains and the worktree domains that replace them in copied `.env` files, both with the TLD.
    var replacements: [String: String]

    var isEmpty: Bool { sites.isEmpty && processes.isEmpty }

    /// Leaves out sites and apps whose folder the worktree does not have, such as an app that only exists on
    /// another branch.
    func available(in root: URL) -> WorktreePlan {
        var plan = self
        let exists = { (path: String) in FileManager.default.fileExists(atPath: root.appendingPathComponent(path).path) }
        plan.sites = sites.filter { exists($0.path) }
        plan.processes = processes.filter { exists($0.cwd + "/package.json") }
        return plan
    }

    static func slug(_ name: String) -> String {
        var result = "", dash = false
        for scalar in name.lowercased().unicodeScalars {
            if scalar.isASCII && CharacterSet.alphanumerics.contains(scalar) { result.unicodeScalars.append(scalar); dash = false }
            else if !dash && !result.isEmpty { result.append("-"); dash = true }
        }
        while result.hasSuffix("-") { result.removeLast() }
        let short = String(result.prefix(30))
        let trimmed = short.hasSuffix("-") ? String(short.dropLast()) : short
        return trimmed.isEmpty ? "worktree" : trimmed
    }

    static func make(main: URL, worktree: String, tld: String = "test") throws -> WorktreePlan {
        let slug = slug(worktree)
        var plan = WorktreePlan(slug: slug, sites: [], processes: [], copy: [], clone: [], replacements: [:])
        let fm = FileManager.default
        let files = scan(main, depth: 3)
        for file in files.filter({ $0.hasSuffix("/" + YerdProjectFile.fileName) || $0 == YerdProjectFile.fileName }) {
            let folder = file == YerdProjectFile.fileName ? "" : String(file.dropLast(YerdProjectFile.fileName.count + 1))
            let project = try YerdProjectFile(text: String(contentsOf: main.appendingPathComponent(file), encoding: .utf8), folder: folder)
            let renamed = project.name + "-" + slug
            plan.replacements[project.name + "." + tld] = renamed + "." + tld
            var domains: [String] = []
            for domain in project.domains {
                let bare = domain.hasSuffix("." + tld) ? String(domain.dropLast(tld.count + 1)) : domain
                if bare == project.name { continue }
                if bare.hasPrefix("*.") {
                    let base = String(bare.dropFirst(2))
                    if base != project.name { plan.replacements[base + "." + tld] = base + "-" + slug + "." + tld }
                    domains.append("*." + (base == project.name ? renamed : base + "-" + slug))
                } else {
                    plan.replacements[bare + "." + tld] = bare + "-" + slug + "." + tld
                    domains.append(bare + "-" + slug)
                }
            }
            if project.proxy != nil {
                let manifest = main.appendingPathComponent(folder).appendingPathComponent("package.json")
                guard let data = try? Data(contentsOf: manifest),
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      (json["scripts"] as? [String: Any])?["dev"] != nil else { continue }
                plan.processes.append(Process(name: project.name, run: runner(main.appendingPathComponent(folder)) + " dev",
                                              cwd: folder.isEmpty ? "." : folder, proxy: renamed, domains: domains,
                                              secure: project.secure, mainPort: project.proxy.flatMap { URL(string: $0)?.port }))
            } else {
                plan.sites.append(Site(name: renamed, path: folder.isEmpty ? "." : folder, php: project.php,
                                       secure: project.secure, domains: domains))
            }
        }
        for file in files where URL(fileURLWithPath: file).lastPathComponent == ".env" { plan.copy.append(file) }
        for file in files {
            let name = URL(fileURLWithPath: file).lastPathComponent
            let parent = (file as NSString).deletingLastPathComponent
            let sibling = parent.isEmpty ? "" : parent + "/"
            if name == "composer.json", fm.fileExists(atPath: main.appendingPathComponent(sibling + "vendor").path) {
                plan.clone.append(sibling + "vendor")
            }
            if name == "package.json", fm.fileExists(atPath: main.appendingPathComponent(sibling + "node_modules").path) {
                plan.clone.append(sibling + "node_modules")
            }
        }
        plan.copy.sort(); plan.clone.sort()
        return plan
    }

    /// The package manager a folder uses, from its lock file.
    static func runner(_ folder: URL) -> String {
        let fm = FileManager.default
        if fm.fileExists(atPath: folder.appendingPathComponent("bun.lock").path)
            || fm.fileExists(atPath: folder.appendingPathComponent("bun.lockb").path) { return "bun run" }
        if fm.fileExists(atPath: folder.appendingPathComponent("pnpm-lock.yaml").path) { return "pnpm run" }
        if fm.fileExists(atPath: folder.appendingPathComponent("yarn.lock").path) { return "yarn run" }
        return "npm run"
    }

    /// Files up to `depth` folders below the main checkout, skipping dependency, build and Git folders.
    static func scan(_ main: URL, depth: Int) -> [String] {
        let skip: Set<String> = [".git", "node_modules", "vendor", "build", "dist", "storage", ".nuxt", ".output", "target", "public"]
        var result: [String] = []
        func walk(_ relative: String, _ level: Int) {
            let url = relative.isEmpty ? main : main.appendingPathComponent(relative)
            guard let entries = try? FileManager.default.contentsOfDirectory(atPath: url.path) else { return }
            for entry in entries.sorted() {
                let path = relative.isEmpty ? entry : relative + "/" + entry
                var directory: ObjCBool = false
                guard FileManager.default.fileExists(atPath: main.appendingPathComponent(path).path, isDirectory: &directory) else { continue }
                if directory.boolValue {
                    if level < depth && !skip.contains(entry) { walk(path, level + 1) }
                } else {
                    result.append(path)
                }
            }
        }
        walk("", 0)
        return result
    }

    /// Swaps every main domain in a dotenv value for the worktree's, also inside URLs and subdomains, but never inside
    /// a longer name: with `app.test` mapped, `my-app.test` stays.
    static func swapDomains(in value: String, _ replacements: [String: String]) -> String {
        var text = value
        for (from, to) in replacements.sorted(by: { $0.key.count > $1.key.count }) {
            let pattern = "(?<![A-Za-z0-9-])" + NSRegularExpression.escapedPattern(for: from) + "(?![A-Za-z0-9-])"
            text = text.replacingOccurrences(of: pattern, with: NSRegularExpression.escapedTemplate(for: to), options: .regularExpression)
        }
        return text
    }

    /// The main checkout of the repository that holds `root`: the folder above the shared `.git` directory.
    static func mainCheckout(of root: URL) -> URL {
        guard let common = try? GitRepository.call(root, ["rev-parse", "--path-format=absolute", "--git-common-dir"]).line else {
            return root
        }
        let url = URL(fileURLWithPath: common, isDirectory: true).resolvingSymlinksInPath()
        return url.lastPathComponent == ".git" ? url.deletingLastPathComponent().standardizedFileURL : root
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

    /// Rewrites the values that mention a main domain, keeping every other line exactly as it was.
    static func swapDomains(_ text: String, _ replacements: [String: String]) -> String {
        let newline = text.contains("\r\n") ? "\r\n" : "\n"
        var values: [String: String] = [:]
        for raw in text.components(separatedBy: newline) {
            var body = raw.trimmingCharacters(in: .whitespaces)
            if body.hasPrefix("export ") { body = String(body.dropFirst(7)) }
            guard !body.hasPrefix("#"), let equals = body.firstIndex(of: "=") else { continue }
            let key = body[..<equals].trimmingCharacters(in: .whitespaces)
            guard let value = value(of: key, in: raw) else { continue }
            let swapped = WorktreePlan.swapDomains(in: value, replacements)
            if swapped != value { values[key] = swapped }
        }
        return values.isEmpty ? text : merge(text, values)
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

/// A new worktree and branch, named by the person, next to the main checkout in `<repository>-worktrees/<name>`.
enum NewWorkspace {
    static func folder(for main: URL, name: String) -> URL {
        main.deletingLastPathComponent().appendingPathComponent(main.lastPathComponent + "-worktrees", isDirectory: true)
            .appendingPathComponent(WorktreePlan.slug(name), isDirectory: true)
    }

    /// What `make` did: a new worktree, or one that already had the branch or folder and now serves as the workspace.
    struct Made: Equatable {
        var folder: URL
        var branch: String
        /// False when an existing worktree is reused.
        var created: Bool
        var newBranch: Bool
        /// The branch or commit a new branch started from, `origin/<branch>` for a remote branch.
        var base: String?
    }

    /// Makes the workspace's worktree, or returns the existing worktree when there already is one (see `make`).
    static func create(from root: URL, name: String, base: String? = nil) throws -> URL {
        try make(from: root, name: name, base: base).folder
    }

    /// The workspace for a task or branch name. An existing branch becomes the workspace rather than an error:
    /// a name that is a branch as typed (`chore/dev-ports-yerd`) uses that branch, otherwise the branch is the name's
    /// slug. A local branch is checked out, a branch only on origin is checked out tracking it, and a new branch starts
    /// from `base` or the current branch. A branch that a worktree already has, or a folder that already is a worktree
    /// of the repository, is returned as it is. Registrations of worktrees whose folders were deleted are pruned first,
    /// so their branches are free again.
    static func make(from root: URL, name: String, base: String? = nil) throws -> Made {
        guard name.unicodeScalars.contains(where: { $0.isASCII && CharacterSet.alphanumerics.contains($0) }) else {
            throw WorkspaceError("Name the task with letters or digits.")
        }
        let repo = try GitRepository(folder: root)
        let main = WorktreePlan.mainCheckout(of: repo.root)
        _ = try? GitRepository.call(main, ["worktree", "prune"])
        let typed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        func has(_ ref: String) -> Bool { (try? GitRepository.call(main, ["rev-parse", "--verify", "--quiet", ref])) != nil }
        let valid = !typed.hasPrefix("-") && (try? GitRepository.call(main, ["check-ref-format", "--branch", typed])) != nil
        let branch = valid && (has("refs/heads/" + typed) || has("refs/remotes/origin/" + typed)) ? typed : WorktreePlan.slug(name)
        let folder = folder(for: main, name: name)
        let worktrees = try list(main)
        if let path = worktrees.first(where: { $0.branch == branch })?.path {
            guard path != canonical(main) else {
                throw WorkspaceError("\(branch) is checked out in the main checkout, \(main.path). A workspace needs its own branch: "
                                     + "choose another name, or switch the main checkout to another branch first.")
            }
            return Made(folder: URL(fileURLWithPath: path, isDirectory: true), branch: branch, created: false, newBranch: false)
        }
        if FileManager.default.fileExists(atPath: folder.path) {
            guard let existing = worktrees.first(where: { $0.path == canonical(folder) }), existing.path != canonical(main) else {
                throw WorkspaceError("\(folder.path) already exists and is not a worktree of \(main.lastPathComponent). Choose another name.")
            }
            return Made(folder: URL(fileURLWithPath: existing.path, isDirectory: true), branch: existing.branch ?? "",
                        created: false, newBranch: false)
        }
        let start = base?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !start.isEmpty {
            guard !start.hasPrefix("-"), !start.contains(where: { $0.isWhitespace || $0.isNewline }), has(start + "^{commit}") else {
                throw WorkspaceError("\(start) is not a branch or commit in \(main.lastPathComponent).")
            }
        }
        try FileManager.default.createDirectory(at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
        let made: Made
        if has("refs/heads/" + branch) {
            _ = try GitRepository.call(main, ["worktree", "add", folder.path, branch])
            made = Made(folder: folder, branch: branch, created: true, newBranch: false)
        } else if has("refs/remotes/origin/" + branch) {
            _ = try GitRepository.call(main, ["worktree", "add", "--track", "-b", branch, folder.path, "origin/" + branch])
            made = Made(folder: folder, branch: branch, created: true, newBranch: true, base: "origin/" + branch)
        } else {
            // A remote branch as the start would otherwise become the upstream, so a plain push would go to origin/main.
            _ = try GitRepository.call(main, ["worktree", "add", "--no-track", "-b", branch, folder.path, start.isEmpty ? "HEAD" : start])
            made = Made(folder: folder, branch: branch, created: true, newBranch: true, base: start.isEmpty ? repo.branch() : start)
        }
        return Made(folder: try GitRepository(folder: made.folder).root, branch: made.branch, created: true,
                    newBranch: made.newBranch, base: made.base)
    }

    /// The repository's worktrees with the branch each has checked out.
    static func list(_ main: URL) throws -> [(path: String, branch: String?)] {
        var result: [(path: String, branch: String?)] = []
        for block in try GitRepository.call(main, ["worktree", "list", "--porcelain"]).string.components(separatedBy: "\n\n") {
            var path: String?, branch: String?
            for line in block.components(separatedBy: "\n") {
                if line.hasPrefix("worktree ") { path = canonical(URL(fileURLWithPath: String(line.dropFirst(9)), isDirectory: true)) }
                if line.hasPrefix("branch refs/heads/") { branch = String(line.dropFirst(18)) }
            }
            if let path { result.append((path, branch)) }
        }
        return result
    }

    private static func canonical(_ url: URL) -> String { url.resolvingSymlinksInPath().standardizedFileURL.path }
}

/// A task that changes several repositories with one Claude Code session. The session runs in the task's own
/// worktree, and each other repository it changes gets a worktree and branch with the same name, so two tasks that
/// need the same repository never share a checkout.
enum TaskWorktree {
    /// The task's name, from the folder of a linked worktree. A main checkout is no task.
    static func task(of root: URL) -> String? {
        ProjectTree.mainCheckout(of: root.path) == root.path ? nil : WorktreePlan.slug(root.lastPathComponent)
    }

    /// The repository a tool call names, among main checkouts: by folder name, ignoring case, or by path.
    static func repository(named name: String, among mains: [String]) throws -> String {
        let text = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches: [String]
        if text.hasPrefix("/") || text.hasPrefix("~") {
            let path = URL(fileURLWithPath: (text as NSString).expandingTildeInPath, isDirectory: true)
                .resolvingSymlinksInPath().standardizedFileURL.path
            matches = mains.filter { $0 == path || ProjectTree.mainCheckout(of: path) == $0 }
        } else {
            matches = mains.filter { URL(fileURLWithPath: $0).lastPathComponent.caseInsensitiveCompare(text) == .orderedSame }
        }
        if matches.count == 1 { return matches[0] }
        if matches.isEmpty {
            let names = mains.map { URL(fileURLWithPath: $0).lastPathComponent }.joined(separator: ", ")
            throw WorkspaceError("No repository named \(text) in Hiterminal's Projects. Add it with + in Projects first."
                                 + (names.isEmpty ? "" : " Available: \(names)."))
        }
        throw WorkspaceError("\(text) matches several repositories. Pass one of these paths: " + matches.joined(separator: ", "))
    }

    /// The branch a new task worktree starts from: the remote's default branch when Git knows it, then main or
    /// master, then whatever the main checkout has checked out.
    static func base(of main: URL) -> String {
        if let ref = try? GitRepository.call(main, ["symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD"]).line,
           !ref.isEmpty { return ref }
        for name in ["main", "master"]
        where (try? GitRepository.call(main, ["rev-parse", "--verify", "--quiet", "refs/heads/" + name])) != nil {
            return name
        }
        return "HEAD"
    }

    /// The task's worktree in the repository whose main checkout is `main`: `<main>-worktrees/<task>` on branch
    /// `<task>`. An existing worktree of that repository on that branch is reused; any other folder there is refused.
    static func ensure(task: String, in main: URL) throws -> (folder: URL, created: Bool, base: String?) {
        _ = try? GitRepository.call(main, ["worktree", "prune"])
        let folder = NewWorkspace.folder(for: main, name: task)
        let branch = folder.lastPathComponent
        if FileManager.default.fileExists(atPath: folder.path) {
            guard let repo = try? GitRepository(folder: folder), repo.root.path == folder.resolvingSymlinksInPath().path,
                  ProjectTree.mainCheckout(of: repo.root.path) == main.path, repo.branch() == branch else {
                throw WorkspaceError("\(folder.path) already exists and is not the \(branch) worktree of \(main.lastPathComponent).")
            }
            return (repo.root, false, nil)
        }
        try FileManager.default.createDirectory(at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
        let exists = (try? GitRepository.call(main, ["rev-parse", "--verify", "--quiet", "refs/heads/" + branch])) != nil
        let base = exists ? nil : base(of: main)
        // --no-track: a branch made from origin/main must not push to main.
        _ = try GitRepository.call(main, base.map { ["worktree", "add", "--no-track", "-b", branch, folder.path, $0] }
                                         ?? ["worktree", "add", folder.path, branch])
        return (try GitRepository(folder: folder).root, true, base)
    }

    static let settingsPath = ".claude/settings.local.json"

    /// Lets the Claude Code session in `root` read and edit `folders`, by listing them in
    /// `permissions.additionalDirectories` of its local settings, which Claude Code reloads when they change.
    /// Keeps every other setting, and keeps the file out of Git when nothing ignores it yet.
    static func grantAccess(to folders: [String], from root: URL) throws {
        try editDirectories(root) { list in list += folders.filter { !list.contains($0) } }
        let ignored = try? GitRepository.call(root, ["check-ignore", "-q", settingsPath], allowed: [0, 1]).status == 0
        let tracked = try? GitRepository.call(root, ["ls-files", "--error-unmatch", settingsPath], allowed: [0, 1]).status == 0
        guard ignored == false, tracked == false,
              let exclude = try? GitRepository.call(root, ["rev-parse", "--path-format=absolute", "--git-path", "info/exclude"]).line
        else { return }
        let url = URL(fileURLWithPath: exclude)
        let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        let line = "/" + settingsPath
        guard !text.split(whereSeparator: \.isNewline).contains(where: { $0 == line }) else { return }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data((text.isEmpty || text.hasSuffix("\n") ? text : text + "\n").appending(line + "\n").utf8).write(to: url)
    }

    /// Takes `folders` back out of the local settings that `grantAccess` wrote.
    static func revokeAccess(to folders: [String], from root: URL) throws {
        try editDirectories(root) { list in list.removeAll { folders.contains($0) } }
    }

    private static func editDirectories(_ root: URL, _ change: (inout [String]) -> Void) throws {
        let file = root.appendingPathComponent(settingsPath)
        let exists = FileManager.default.fileExists(atPath: file.path)
        var settings: [String: Any] = [:]
        if exists {
            guard let object = try? JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any] else {
                throw WorkspaceError("\(file.path) is not a JSON object, so Hiterminal left it alone.")
            }
            settings = object
        }
        guard settings["permissions"] == nil || settings["permissions"] is [String: Any] else {
            throw WorkspaceError("permissions in \(file.path) is not an object, so Hiterminal left it alone.")
        }
        var permissions = settings["permissions"] as? [String: Any] ?? [:]
        guard permissions["additionalDirectories"] == nil || permissions["additionalDirectories"] is [String] else {
            throw WorkspaceError("permissions.additionalDirectories in \(file.path) is not a list of paths, so Hiterminal left it alone.")
        }
        let before = permissions["additionalDirectories"] as? [String] ?? []
        var list = before
        change(&list)
        guard list != before else { return }
        permissions["additionalDirectories"] = list.isEmpty ? nil : list
        settings["permissions"] = permissions.isEmpty ? nil : permissions
        let data = try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try (data + Data("\n".utf8)).write(to: file, options: .atomic)
    }
}

/// The Projects sidebar order: each project, followed by its saved worktrees, which are nested under it. A worktree
/// whose main checkout is not in Projects stays at the top level.
enum ProjectTree {
    struct Row: Equatable { let index: Int; let nested: Bool }

    static func rows(_ paths: [String], main: (String) -> String) -> [Row] {
        let saved = Set(paths)
        let parents = paths.map { path -> String? in
            let owner = main(path)
            return owner != path && saved.contains(owner) ? owner : nil
        }
        var rows: [Row] = []
        for (index, path) in paths.enumerated() where parents[index] == nil {
            rows.append(Row(index: index, nested: false))
            rows += paths.indices.filter { parents[$0] == path }.map { Row(index: $0, nested: true) }
        }
        return rows
    }

    /// The main checkout of the folder at `path`, read from a linked worktree's `.git` file without running Git.
    /// A main checkout, or any other folder, is its own.
    static func mainCheckout(of path: String) -> String {
        let root = URL(fileURLWithPath: path, isDirectory: true)
        guard let text = try? String(contentsOf: root.appendingPathComponent(".git"), encoding: .utf8),
              let line = text.split(whereSeparator: \.isNewline).first, line.hasPrefix("gitdir:") else { return path }
        let gitdir = URL(fileURLWithPath: line.dropFirst(7).trimmingCharacters(in: .whitespaces), isDirectory: true,
                         relativeTo: root)
        let commondir = (try? String(contentsOf: gitdir.appendingPathComponent("commondir"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "../.."
        let common = URL(fileURLWithPath: commondir, isDirectory: true, relativeTo: gitdir)
            .resolvingSymlinksInPath().standardizedFileURL
        guard common.lastPathComponent == ".git" else { return path }
        return common.deletingLastPathComponent().path
    }
}

/// Whether a worktree's Claude Code tabs are working, from how recently they wrote output: Claude Code animates its
/// spinner while it works and goes quiet when it finishes or stops for a permission prompt. A burst shorter than
/// `settle`, such as a redraw after a resize, is not work. Work that stops while you look elsewhere asks for attention.
struct ClaudeActivity: Equatable {
    static let quiet: TimeInterval = 1.5, settle: TimeInterval = 3
    private(set) var working = false
    private(set) var attention = false
    private var since: Date?

    /// Returns whether `working` or `attention` changed. `watched` is true while the worktree is on screen.
    mutating func update(lastOutput: Date?, now: Date, watched: Bool) -> Bool {
        let before = (working, attention)
        if let lastOutput, now.timeIntervalSince(lastOutput) < Self.quiet {
            let start = since ?? now
            since = start
            if now.timeIntervalSince(start) >= Self.settle { working = true }
        } else {
            if working && !watched { attention = true }
            working = false; since = nil
        }
        if watched { attention = false }
        return before != (working, attention)
    }

    mutating func seen() { attention = false }
}
