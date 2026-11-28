import Foundation
import Darwin

@main struct CoreChecks {
    static func environmentChecks(temp: URL) throws {
        let fm = FileManager.default
        let toml = #"""
        # Worktree environments
        [worktree]
        domain = "app-{worktree}"
        copy = [".env", "web/.env"]
        clone = [
          "vendor",   # PHP dependencies
          "web/node_modules",
        ]
        setup = ["echo setup {domain}"]
        idle_minutes = 15

        [worktree.env.".env"]
        APP_DOMAIN = "{domain}.test"
        SESSION_DOMAIN = ".{domain}.test"
        CACHE_PREFIX = "{worktree}:cache:"

        [worktree.env."web/.env"]
        VITE_APP_DOMAIN = "{domain}.test"

        [worktree.database]
        name = "app_{worktree_}"
        create = "createdb {database}"
        setup = "migrate --database={database}"
        drop = "dropdb {database}"
        env = { ".env" = { DB_DATABASE = "{database}" } }

        [site.app]
        path = "public"
        php = "8.4"
        domains = ["*.{domain}"]

        [process.web]
        run = "npm run dev -- --port {port}"
        cwd = "web"
        proxy = "{domain}-web"
        health = "/up"
        env = { NODE_ENV = "development", WORKERS = 2 }
        depends_on = ["api"]

        [process.api]
        run = "serve --port {port}"
        port = 4100
        autostart = false
        """#
        let config = try ProjectConfig(text: toml)
        try check("hiterminal.toml reads worktree settings, multi-line arrays and comments",
                  config.domain == "app-{worktree}" && config.clone == ["vendor", "web/node_modules"] && config.idleMinutes == 15)
        try check("hiterminal.toml reads quoted table names and inline tables",
                  config.env[".env"]?["SESSION_DOMAIN"] == ".{domain}.test" && config.database?.env[".env"]?["DB_DATABASE"] == "{database}")
        try check("hiterminal.toml reads sites and processes",
                  config.sites == [.init(key: "app", name: "{domain}", path: "public", php: "8.4", domains: ["*.{domain}"])]
                  && config.processes.first { $0.name == "web" }?.env == ["NODE_ENV": "development", "WORKERS": "2"]
                  && config.processes.first { $0.name == "api" }?.autostart == false)
        try check("Processes start after their dependencies", config.processesInStartOrder.map(\.name) == ["api", "web"])
        var refused = 0
        for bad in ["[process.x]\ncwd = \".\"", "[process.x]\nrun = \"a\"\ndepends_on = [\"missing\"]",
                    "a = 1\na = 2", "list = [1, 2", "[[tables]]"] {
            do { _ = try ProjectConfig(text: bad) } catch { refused += 1 }
        }
        try check("hiterminal.toml rejects missing commands, unknown dependencies, duplicates and unclosed arrays", refused == 5)
        try check("Worktree names become DNS-safe slugs",
                  TemplateContext.slug("Feature/HIT-123 Refunds!") == "feature-hit-123-refunds" && TemplateContext.slug("___") == "worktree")
        var context = TemplateContext(worktree: "feat-a")
        context.domain = context.render("app-{worktree}"); context.port = 4123; context.ports = ["api": 4100]
        try check("Templates fill worktree, domain and ports",
                  context.render("{domain}|{worktree_}|{port}|{port:api}") == "app-feat-a|feat_a|4123|4100")
        let env = "# App\r\nAPP_DOMAIN=old.test\r\nexport CACHE_PREFIX=x\r\nKEEP=1\r\n"
        let merged = EnvFile.merge(env, ["APP_DOMAIN": "app-a.test", "CACHE_PREFIX": "a:", "NEW": "has space"])
        try check("Env merge replaces keys in place, keeps CRLF and comments, and appends new keys",
                  merged == "# App\r\nAPP_DOMAIN=app-a.test\r\nexport CACHE_PREFIX=a:\r\nKEEP=1\r\n\r\n# Set by Hiterminal for this worktree\r\nNEW=\"has space\"\r\n")
        try check("Env values are read back without quotes", EnvFile.value(of: "NEW", in: merged) == "has space")

        let responses: [String: String] = [
            "status": #"{"type":"status","report":{"daemon_pid":7,"tld":"test"}}"#,
            "sites": #"{"sites":[{"name":"main","document_root":"/r/public","php":"8.4","secure":true,"kind":"linked","added_at":1},{"name":"web","document_root":"/r/web","php":"8.4","secure":true,"kind":"linked"}]}"#,
            "domain list": #"{"domains":[{"name":"main","primary":"main.test","domains":["main.test","*.main.test"],"apex_shadowed_by":null}]}"#,
            "proxy list": #"{"type":"proxies","proxies":[{"name":"api","target":"http://127.0.0.1:4100","secure":true}],"rules":[{"site":"web","prefix":"/","target":"http://127.0.0.1:3200"}]}"#
        ]
        var calls: [[String]] = []
        let yerd = YerdClient { arguments in
            calls.append(arguments)
            let key = arguments.filter { $0 != "--json" }.prefix(2).joined(separator: " ")
            if let body = responses[key] ?? responses[String(key.split(separator: " ").first ?? "")] { return Data(body.utf8) }
            return Data(#"{"type":"ok"}"#.utf8)
        }
        let snapshot = try yerd.snapshot()
        try check("Yerd snapshot joins sites, domains and proxy upstreams",
                  snapshot.running && snapshot.sites.map(\.primary) == ["main.test", "web.test"]
                  && snapshot.sites[0].domains == ["main.test", "*.main.test"] && snapshot.sites[1].upstream == "http://127.0.0.1:3200"
                  && snapshot.proxies.first?.name == "api" && snapshot.sites[0].url == "https://main.test")

        let main = temp.appendingPathComponent("env-main", isDirectory: true)
        try fm.createDirectory(at: main.appendingPathComponent("vendor/pkg"), withIntermediateDirectories: true)
        try fm.createDirectory(at: main.appendingPathComponent("web/node_modules/lib"), withIntermediateDirectories: true)
        try fm.createDirectory(at: main.appendingPathComponent("public"), withIntermediateDirectories: true)
        try Data("<?php echo 1;\n".utf8).write(to: main.appendingPathComponent("public/index.php"))
        try Data("dep\n".utf8).write(to: main.appendingPathComponent("vendor/pkg/a.php"))
        try Data("lib\n".utf8).write(to: main.appendingPathComponent("web/node_modules/lib/index.js"))
        try Data(".env\n/vendor/\nnode_modules/\n".utf8).write(to: main.appendingPathComponent(".gitignore"))
        try Data("APP_DOMAIN=main.test\nDB_DATABASE=app\nSECRET=s\n".utf8).write(to: main.appendingPathComponent(".env"))
        chmod(main.appendingPathComponent(".env").path, 0o640)
        try Data("VITE_APP_DOMAIN=main.test\n".utf8).write(to: main.appendingPathComponent("web/.env"))
        try Data(toml.utf8).write(to: main.appendingPathComponent(ProjectConfig.fileName))
        func git(_ cwd: URL, _ args: String...) throws {
            _ = try GitRepository.call(cwd, ["-c", "user.name=F", "-c", "user.email=f@example.invalid", "-c", "commit.gpgSign=false"] + args)
        }
        try git(main, "init", "-q", "-b", "main"); try git(main, "add", "public", ".gitignore"); try git(main, "commit", "-qm", "base")
        let worktree = temp.appendingPathComponent("Feat A", isDirectory: true)
        try git(main, "worktree", "add", "-q", "-b", "feat-a", worktree.path)
        let repo = try GitRepository(folder: worktree)
        guard let (loaded, loadedMain) = try ProjectConfig.load(for: repo.root) else { throw WorkspaceError("FAILED: config not found") }
        try check("A worktree reads hiterminal.toml from the main checkout, even uncommitted",
                  loaded == config && loadedMain.path == (try GitRepository(folder: main)).root.path)
        let mainEnv = WorktreeEnvironment(root: try GitRepository(folder: main).root, main: loadedMain, config: loaded, yerd: yerd)
        var mainRefused = false
        do { _ = try mainEnv.provision() } catch { mainRefused = true }
        try check("The main checkout is never provisioned", mainRefused)
        calls.removeAll()
        let environment = WorktreeEnvironment(root: repo.root, main: loadedMain, config: loaded, yerd: yerd)
        let (record, script) = try environment.provision(ports: ["web": 4200])
        let worktreeEnv = try String(contentsOf: repo.root.appendingPathComponent(".env"), encoding: .utf8)
        try check("Provisioning copies .env and sets the worktree's domain, cookie and cache prefix",
                  EnvFile.value(of: "APP_DOMAIN", in: worktreeEnv) == "app-feat-a.test"
                  && EnvFile.value(of: "SESSION_DOMAIN", in: worktreeEnv) == ".app-feat-a.test"
                  && EnvFile.value(of: "CACHE_PREFIX", in: worktreeEnv) == "feat-a:cache:"
                  && EnvFile.value(of: "SECRET", in: worktreeEnv) == "s")
        try check("The shared database is kept", EnvFile.value(of: "DB_DATABASE", in: worktreeEnv) == "app" && record.database == nil)
        var info = stat(); stat(repo.root.appendingPathComponent(".env").path, &info)
        try check("Env file permissions survive", info.st_mode & 0o777 == 0o640)
        try check("Nested env files get their values",
                  EnvFile.value(of: "VITE_APP_DOMAIN", in: try String(contentsOf: repo.root.appendingPathComponent("web/.env"), encoding: .utf8)) == "app-feat-a.test")
        try check("Dependency folders are cloned from the main checkout",
                  try String(contentsOf: repo.root.appendingPathComponent("vendor/pkg/a.php"), encoding: .utf8) == "dep\n"
                  && fm.fileExists(atPath: repo.root.appendingPathComponent("web/node_modules/lib/index.js").path))
        try check("The Yerd site is linked on the worktree's domain with PHP, HTTPS and its wildcard",
                  calls == [["link", "app-feat-a", repo.root.appendingPathComponent("public").path], ["use", "app-feat-a", "8.4"],
                            ["secure", "app-feat-a"], ["domain", "add", "app-feat-a", "*.app-feat-a.test"],
                            ["proxy", "add", "app-feat-a-web", "http://127.0.0.1:4200"], ["secure", "app-feat-a-web"]])
        try check("The record keeps what to tear down",
                  record.sites == ["app-feat-a"] && record.proxies == ["app-feat-a-web"] && record.slug == "feat-a"
                  && record.ports == ["web": 4200])
        try check("Setup commands are rendered into one script", script == "set -e\necho setup app-feat-a")
        try Data("APP_DOMAIN=edited\n".utf8).write(to: repo.root.appendingPathComponent("web/marker"))
        calls.removeAll()
        _ = try environment.provision(previous: record)
        try check("Setting up again first removes the previous site and proxy",
                  calls.prefix(2) == [["unlink", "app-feat-a"], ["proxy", "remove", "app-feat-a-web"]])
        try check("Provisioning again keeps files that already exist",
                  fm.fileExists(atPath: repo.root.appendingPathComponent("web/marker").path)
                  && EnvFile.value(of: "SECRET", in: try String(contentsOf: repo.root.appendingPathComponent(".env"), encoding: .utf8)) == "s")
        calls.removeAll()
        let (own, ownScript) = try environment.provision(mode: .own)
        try check("Its own database sets DB_DATABASE and runs create and setup first",
                  own.database == "app_feat_a"
                  && EnvFile.value(of: "DB_DATABASE", in: try String(contentsOf: repo.root.appendingPathComponent(".env"), encoding: .utf8)) == "app_feat_a"
                  && ownScript == "set -e\ncreatedb app_feat_a\nmigrate --database=app_feat_a\necho setup app-feat-a")
        calls.removeAll()
        var withProxy = own; withProxy.proxies = ["app-feat-a-web"]
        let teardown = environment.teardown(withProxy)
        try check("Teardown unlinks sites, removes proxies and drops its own database",
                  teardown.errors.isEmpty && calls == [["unlink", "app-feat-a"], ["proxy", "remove", "app-feat-a-web"]]
                  && teardown.script == "set -e\ndropdb app_feat_a")
        let ports = PortPool.allocate(["a", "b", "c"], taken: [4101], isFree: { $0 != 4100 })
        try check("Ports skip busy and already given ports", ports == ["a": 4102, "b": 4103, "c": 4104])
        try check("A real busy port is detected", !PortPool.isFree({
            let fd = socket(AF_INET, SOCK_STREAM, 0); var a = sockaddr_in(); a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            a.sin_family = sa_family_t(AF_INET); a.sin_addr.s_addr = inet_addr("127.0.0.1"); a.sin_port = 0
            _ = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
            listen(fd, 1); var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) } }
            return Int(UInt16(bigEndian: a.sin_port))
        }()))
        let saved = try JSONDecoder().decode(EnvironmentRecord.self, from: JSONEncoder().encode(record))
        try check("Environment records round-trip through JSON", saved == record)
    }

    static var checks = 0
    static func check(_ description: String, _ condition: @autoclosure () throws -> Bool) throws {
        if try !condition() { throw WorkspaceError("FAILED: " + description) }
        checks += 1; print("PASS", description)
    }
    static func main() throws {
        let fm = FileManager.default
        let temp = fm.temporaryDirectory.appendingPathComponent("cw-check-\(UUID())", isDirectory: true)
        try fm.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: temp) }
        let root = temp.appendingPathComponent("project with spaces", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        @discardableResult func git(_ args: String...) throws -> String {
            try GitRepository.call(root, ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                                          "-c", "core.hooksPath=/dev/null", "-c", "commit.gpgSign=false"] + args).line
        }
        func write(_ name: String, _ text: String) throws { try Data(text.utf8).write(to: root.appendingPathComponent(name)) }
        try git("init", "-b", "main")
        let repo = try GitRepository(folder: root)
        try check("Unborn worktree is clean", try repo.workingChanges().isEmpty)
        try write("renamed-before.txt", "rename me\n"); try write("delete.txt", "delete me\n")
        try write("edit.txt", "original\n"); try write(".gitignore", ".env*\nignored*\n")
        try git("add", ".")
        try check("Staged files before first commit", try repo.workingChanges().count == 4)
        try git("commit", "-qm", "base")
        try git("switch", "-c", "stack/parent")
        try write("parent.txt", "parent change\n"); try git("add", "."); try git("commit", "-qm", "parent")
        try git("switch", "-c", "stack/child")
        try write("child.txt", "child change\n"); try git("add", "."); try git("commit", "-qm", "child")
        let second = temp.appendingPathComponent("other worktree")
        try git("worktree", "add", "-q", second.path, "main")
        let repo2 = try GitRepository(folder: second)
        try check("Worktree roots are distinct", repo.root != repo2.root)
        try check("Each worktree has its own branch", repo.branch() == "stack/child" && repo2.branch() == "main")
        try check("Linked worktrees watch common refs", !Set(repo.watchPaths).intersection(repo2.watchPaths).isEmpty)
        try git("mv", "renamed-before.txt", "new name.txt"); try fm.removeItem(at: root.appendingPathComponent("delete.txt"))
        try write("edit.txt", "staged line\n"); try git("add", "edit.txt"); try write("edit.txt", "staged line\nunstaged line\n")
        try write("untracked\nname.txt", "new file content\n"); try write("ignored-local", "ignored\n")
        let working = try repo.workingChanges()
        try check("Renames are labelled", working.contains { $0.status == "R" && $0.name.contains("→ new name.txt") })
        try check("Deletes are shown", working.contains { $0.name == "delete.txt" && $0.status == "D" })
        try check("Staged and unstaged changes are combined", working.contains { $0.name == "edit.txt" && $0.text.contains("+staged line\n+unstaged line") })
        try check("Untracked paths can contain newlines", working.contains { $0.name == "untracked\nname.txt" && $0.text.contains("+new file content") })
        try check("Ignored paths are excluded", !working.contains { $0.name == "ignored-local" })
        try check("Committed branch changes are excluded", !working.contains { ["parent.txt", "child.txt"].contains($0.name) })
        try check("Second worktree stays clean", try repo2.workingChanges().isEmpty)
        let envURL = root.appendingPathComponent(".env")
        let raw = Data([0xef, 0xbb, 0xbf]) + Data("# comment\r\nAPI_KEY=\"old\"\r\nEMPTY=''".utf8)
        try raw.write(to: envURL)
        chmod(envURL.path, 0o640)
        let draft = try FileDraft(folder: root, path: ".env")
        draft.text = draft.text.replacingOccurrences(of: "old", with: "new"); try draft.save()
        try check("BOM, CRLF, quotes, comment and missing final newline survive editing",
                  try Data(contentsOf: envURL) == Data([0xef, 0xbb, 0xbf]) + Data("# comment\r\nAPI_KEY=\"new\"\r\nEMPTY=''".utf8))
        var info = stat(); stat(envURL.path, &info)
        try check("Permission bits survive atomic replacement", info.st_mode & 0o777 == 0o640)
        draft.text = "local"; try write(".env", "external\n")
        do { try draft.save(); throw WorkspaceError("Missing conflict") }
        catch { try check("External change retains draft and disk", draft.conflicted && draft.text == "local" && (try Data(contentsOf: envURL)) == Data("external\n".utf8)) }
        try draft.reload(); try check("Explicit reload clears conflict", draft.text == "external\n" && !draft.conflicted)
        let fresh = try FileDraft(folder: root, path: ".env.local"); fresh.text = "X=1\n"; try fresh.save()
        stat(fresh.url.path, &info)
        try check("New env file is private", info.st_mode & 0o777 == 0o600)
        fresh.text = "X=2\n"; try fm.removeItem(at: fresh.url)
        do { try fresh.save(); throw WorkspaceError("Missing deletion conflict") }
        catch { try check("Deleted env is not silently recreated", fresh.conflicted && !fm.fileExists(atPath: fresh.url.path)) }
        try fm.createSymbolicLink(at: fresh.url, withDestinationURL: envURL)
        var refused = false
        do { _ = try FileDraft(folder: root, path: ".env.local") } catch { refused = true }
        try check("Symlink does not overwrite target", refused)
        let nested = root.appendingPathComponent("services/api/.config")
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        try write("services/api/.config/.env.production", "# nested\nX=1\n")
        let paths = FileListing.search(root: root, query: ".env", cancelled: { false }).map(\.path)
        try check("Search finds ignored files inside nested hidden folders", paths.contains("services/api/.config/.env.production"))
        let nestedDraft = try FileDraft(folder: root, path: "services/api/.config/.env.production")
        nestedDraft.text += "PORT=4000\n"; try nestedDraft.save()
        try check("Nested file edits reach the original path", try String(contentsOf: nestedDraft.url, encoding: .utf8).hasSuffix("PORT=4000\n"))
        let source = try FileDraft(folder: root, path: "child.txt")
        source.text = "edited source\n"; try source.save()
        try check("General project source can be edited", try String(contentsOf: source.url, encoding: .utf8) == "edited source\n")
        try fm.createSymbolicLink(at: root.appendingPathComponent("outside"), withDestinationURL: second)
        var rejected = 0
        for path in ["../outside", "outside/child.txt", "/tmp/example"] {
            do { _ = try FileDraft(folder: root, path: path) } catch { rejected += 1 }
        }
        try check("Editor confines paths to the worktree", rejected == 3)
        try Data([0, 1, 2]).write(to: root.appendingPathComponent("binary.dat"))
        var binaryRefused = false
        do { _ = try FileDraft(folder: root, path: "binary.dat") } catch { binaryRefused = true }
        try check("Binary files are read-only", binaryRefused)

        let config = temp.appendingPathComponent("claude-config", isDirectory: true)
        try check("Claude project folders encode every non-alphanumeric character",
                  ClaudeHistory.encode("/Users/me/my app/hitpay-core_v2") == "-Users-me-my-app-hitpay-core-v2")
        let chats = ClaudeHistory.folder(for: root, config: config)
        try fm.createDirectory(at: chats, withIntermediateDirectories: true)
        func transcript(_ id: String, _ lines: [String], age: TimeInterval) throws {
            let url = chats.appendingPathComponent(id + ".jsonl")
            try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url)
            try fm.setAttributes([.modificationDate: Date().addingTimeInterval(-age)], ofItemAtPath: url.path)
        }
        let renamed = "11111111-1111-4111-8111-111111111111", titled = "22222222-2222-4222-8222-222222222222"
        let prompted = "33333333-3333-4333-8333-333333333333", empty = "44444444-4444-4444-8444-444444444444"
        try transcript(renamed, [#"{"type":"ai-title","aiTitle":"Generated title"}"#,
                                 #"{"type":"custom-title","customTitle":"Renamed chat"}"#], age: 300)
        try transcript(titled, [#"{"type":"user","message":{"role":"user","content":"first prompt"}}"#,
                                #"{"type":"ai-title","aiTitle":"Older title"}"#,
                                #"{"type":"ai-title","aiTitle":"Fix the refund rounding\nsecond line"}"#], age: 60)
        try transcript(prompted, [#"{"type":"user","isMeta":true,"message":{"role":"user","content":"meta"}}"#,
                                  #"{"type":"user","message":{"role":"user","content":"<command-name>/clear</command-name>"}}"#,
                                  #"{"type":"user","message":{"role":"user","content":[{"type":"text","text":"Add a Pay button\nmore"}]}}"#], age: 10)
        try transcript(empty, [#"{"type":"permission-mode","permissionMode":"default"}"#], age: 1)
        try Data("{}\n".utf8).write(to: chats.appendingPathComponent("not-a-session.jsonl"))
        let listed = ClaudeHistory.chats(for: root, config: config)
        try check("Chat history lists conversations newest first and skips empty or foreign files",
                  listed.map(\.id) == [prompted, titled, renamed])
        try check("A /rename title wins over the generated title", listed.last?.title == "Renamed chat")
        try check("The latest generated title is used, first line only", listed[1].title == "Fix the refund rounding")
        try check("Without a title, the first typed prompt names the chat", listed[0].title == "Add a Pay button")
        try check("History honours its limit", ClaudeHistory.chats(for: root, limit: 1, config: config).map(\.id) == [prompted])
        try check("A saved session resumes only when its transcript exists",
                  ClaudeHistory.exists(titled, root: root, config: config)
                  && !ClaudeHistory.exists("55555555-5555-4555-8555-555555555555", root: root, config: config)
                  && !ClaudeHistory.exists("../escape", root: root, config: config))
        let alias = temp.appendingPathComponent("alias")
        try fm.createSymbolicLink(at: alias, withDestinationURL: root)
        try check("A worktree opened through a symlink finds the same history", ClaudeHistory.folder(for: alias, config: config) == chats)
        let saved = [SavedClaudeTab(session: titled, name: "Refunds")]
        try check("Saved Claude tabs round-trip through JSON",
                  try JSONDecoder().decode([SavedClaudeTab].self, from: JSONEncoder().encode(saved)) == saved)
        try environmentChecks(temp: temp)
        print("\(checks) core checks passed")
    }
}
