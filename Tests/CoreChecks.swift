import Foundation
import Darwin

@main struct CoreChecks {
    static func updateChecks(temp: URL) throws {
        let remote = temp.appendingPathComponent("update-remote.git"), source = temp.appendingPathComponent("update-source")
        let other = temp.appendingPathComponent("update-other")
        func git(_ cwd: URL, _ args: String...) throws -> String {
            try GitRepository.call(cwd, ["-c", "user.name=F", "-c", "user.email=f@example.invalid", "-c", "commit.gpgSign=false"] + args).line
        }
        _ = try git(temp, "init", "-q", "--bare", "-b", "main", remote.path)
        _ = try git(temp, "clone", "-q", remote.path, source.path)
        try Data("one\n".utf8).write(to: source.appendingPathComponent("file"))
        _ = try git(source, "add", "."); _ = try git(source, "commit", "-qm", "First")
        _ = try git(source, "push", "-q", "-u", "origin", "main")
        let built = try git(source, "rev-parse", "HEAD")
        try check("A build of the latest commit has no update",
                  try !Updater.check(source: source, appCommit: built).available)
        _ = try git(temp, "clone", "-q", remote.path, other.path)
        try Data("two\n".utf8).write(to: other.appendingPathComponent("file"))
        _ = try git(other, "commit", "-qam", "Second"); _ = try git(other, "push", "-q")
        let behind = try Updater.check(source: source, appCommit: built)
        try check("A new commit on the upstream branch is an update to pull",
                  behind.available && behind.behind == 1 && behind.branch == "main" && behind.upstream == "origin/main"
                  && behind.commits.count == 1 && behind.commits[0].hasSuffix(" Second"))
        _ = try git(source, "pull", "-q", "--ff-only")
        let rebuild = try Updater.check(source: source, appCommit: built, fetch: false)
        try check("A pulled checkout that is ahead of the app is an update to build",
                  rebuild.available && rebuild.behind == 0 && rebuild.rebuild && rebuild.commits.first?.hasSuffix(" Second") == true)
        try check("An unknown app commit, such as a build from another checkout, asks for nothing",
                  try !Updater.check(source: source, appCommit: "0123456789abcdef0123456789abcdef01234567", fetch: false).available)
        _ = try git(source, "switch", "-q", "-c", "local-only")
        try check("A branch without an upstream only compares with the app",
                  try Updater.check(source: source, appCommit: try git(source, "rev-parse", "HEAD"), fetch: false) ==
                    UpdateStatus(branch: "local-only", upstream: nil, behind: 0, rebuild: false, commits: []))
        try check("The update pulls only when the branch is behind",
                  Updater.buildCommand(source: URL(fileURLWithPath: "/src/it's"), pull: true) == "cd '/src/it'\\''s' && git pull --ff-only && ./build.sh"
                  && Updater.buildCommand(source: URL(fileURLWithPath: "/src"), pull: false) == "cd '/src' && ./build.sh")
        let script = Updater.installScript(built: URL(fileURLWithPath: "/src/build/Hiterminal.app"),
                                           target: URL(fileURLWithPath: "/Applications/Hiterminal.app"), pid: 42,
                                           trash: URL(fileURLWithPath: "/Users/me/.Trash"))
        try check("The installer waits for the app to quit, stages the build, trashes the old app and reopens",
                  script.contains("while kill -0 42") && script.contains("/usr/bin/ditto '/src/build/Hiterminal.app' '/Applications/Hiterminal.app.updating'")
                  && script.contains("mv '/Applications/Hiterminal.app' '/Users/me/.Trash'/") && script.hasSuffix("/usr/bin/open '/Applications/Hiterminal.app'\n"))
        try check("An app run from its build folder is only reopened",
                  !Updater.installScript(built: URL(fileURLWithPath: "/src/build/Hiterminal.app"),
                                         target: URL(fileURLWithPath: "/src/build/Hiterminal.app"), pid: 1,
                                         trash: URL(fileURLWithPath: "/t")).contains("ditto"))
    }

    static func environmentChecks(temp: URL) throws {
        let fm = FileManager.default
        let parsed = try TOML.parse("""
        name = "app"   # site
        php = "8.4"
        secure = true
        domains = [
          "*.app",
          "app-admin",
        ]

        [proxy_rules]
        "/" = "http://127.0.0.1:3100"
        """)
        try check("TOML reads strings, booleans, multi-line arrays, comments and quoted keys",
                  parsed["name"]?.string == "app" && parsed["secure"]?.bool == true
                  && parsed["domains"]?.strings == ["*.app", "app-admin"]
                  && parsed["proxy_rules"]?.table?["/"]?.string == "http://127.0.0.1:3100")
        var refused = 0
        for bad in ["a = 1\na = 2", "list = [1, 2", "[[tables]]", "key"] { do { _ = try TOML.parse(bad) } catch { refused += 1 } }
        try check("TOML rejects duplicates, unclosed arrays, arrays of tables and bare keys", refused == 4)
        try check("Worktree names become DNS-safe slugs",
                  WorktreePlan.slug("Feature/HIT-123 Refunds!") == "feature-hit-123-refunds" && WorktreePlan.slug("___") == "worktree")
        try check("Main domains are swapped inside URLs and subdomains but not inside longer names",
                  WorktreePlan.swapDomains(in: "https://api.app.test/v1,.app.test,my-app.test,app.testing",
                                           ["app.test": "app-feat-a.test"])
                  == "https://api.app-feat-a.test/v1,.app-feat-a.test,my-app.test,app.testing")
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
        func write(_ path: String, _ text: String) throws {
            let url = main.appendingPathComponent(path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
        try write(".yerd.toml", "name = \"app\"\nphp = \"8.4\"\nsecure = true\ndomains = [\"*.app\", \"app-admin\"]\n")
        try write("public/index.php", "<?php echo 1;\n")
        try write("composer.json", "{}\n")
        try write("vendor/pkg/a.php", "dep\n")
        try write(".env", "APP_URL=https://app.test\nSESSION_DOMAIN=.app.test\nADMIN=https://app-admin.test\nOTHER=https://other.test\nSECRET=s\n")
        chmod(main.appendingPathComponent(".env").path, 0o640)
        try write("web/.yerd.toml", "name = \"app-web\"\nsecure = true\n\n[proxy_rules]\n\"/\" = \"http://127.0.0.1:3200\"\n")
        try write("web/package.json", #"{"scripts":{"dev":"vite"}}"#)
        try write("web/bun.lock", "{}\n")
        try write("web/node_modules/lib/index.js", "lib\n")
        try write("web/.env", "API=https://api.app.test\nVITE_PORT=3200\nOTHER_PORT=9999\n")
        try write("tool/.yerd.toml", "name = \"app-tool\"\n\n[proxy_rules]\n\"/\" = \"http://127.0.0.1:3300\"\n")
        try write("tool/package.json", #"{"scripts":{"build":"tsc"}}"#)
        try write(".gitignore", ".env\n/vendor/\nnode_modules/\n")
        func git(_ cwd: URL, _ args: String...) throws {
            _ = try GitRepository.call(cwd, ["-c", "user.name=F", "-c", "user.email=f@example.invalid", "-c", "commit.gpgSign=false"] + args)
        }
        try git(main, "init", "-q", "-b", "main"); try git(main, "add", "."); try git(main, "commit", "-qm", "base")
        let worktree = temp.appendingPathComponent("Feat A", isDirectory: true)
        try git(main, "worktree", "add", "-q", "-b", "feat-a", worktree.path)
        let repo = try GitRepository(folder: worktree)
        let mainRoot = WorktreePlan.mainCheckout(of: repo.root)
        try check("A worktree finds its main checkout", mainRoot.path == (try GitRepository(folder: main)).root.path)
        func activity(_ outputs: [Double?], watched: Bool = false) -> ClaudeActivity {
            var value = ClaudeActivity(), start = Date(timeIntervalSince1970: 0)
            for (second, output) in outputs.enumerated() {
                _ = value.update(lastOutput: output.map { start.addingTimeInterval($0) }, now: start.addingTimeInterval(Double(second)),
                                 watched: watched)
            }
            return value
        }
        try check("Output for a few seconds means Claude is working",
                  activity([0, 0.9, 1.9, 2.9]).working && !activity([0, 0.9, 1.9]).working)
        try check("A short burst, such as a redraw after a resize, is not work and asks for nothing",
                  activity([0, 0.5, 0.5, 0.5, 0.5]) == ClaudeActivity())
        try check("Work that stops in a worktree you are not looking at asks for attention, and looking clears it",
                  activity([0, 1, 2, 3, 3, 3]).attention && !activity([0, 1, 2, 3, 3, 3]).working
                  && !activity([0, 1, 2, 3, 3, 3], watched: true).attention)
        try check("The sidebar finds a worktree's main checkout from its .git file",
                  ProjectTree.mainCheckout(of: repo.root.path) == mainRoot.path
                  && ProjectTree.mainCheckout(of: mainRoot.path) == mainRoot.path
                  && ProjectTree.mainCheckout(of: temp.path) == temp.path)
        let parents = ["/code/app-worktrees/a": "/code/app", "/code/app-worktrees/b": "/code/app", "/code/lone-worktrees/c": "/code/lone"]
        try check("Worktrees are nested under their project; one without its project in the sidebar stays top level",
                  ProjectTree.rows(["/code/app-worktrees/a", "/code/site", "/code/app", "/code/lone-worktrees/c", "/code/app-worktrees/b"],
                                   main: { parents[$0] ?? $0 })
                  == [.init(index: 1, nested: false), .init(index: 2, nested: false), .init(index: 0, nested: true),
                      .init(index: 4, nested: true), .init(index: 3, nested: false)])
        let plan = try WorktreePlan.make(main: mainRoot, worktree: repo.root.lastPathComponent)
        try check("Each Yerd site gets a copy named after the worktree, with its wildcard and aliases",
                  plan.sites == [.init(name: "app-feat-a", path: ".", php: "8.4", secure: true, domains: ["*.app-feat-a", "app-admin-feat-a"])])
        try check("A proxied app with a dev script runs it with its package manager; one without is skipped",
                  plan.processes == [.init(name: "app-web", run: "bun run dev", cwd: "web", proxy: "app-web-feat-a",
                                           domains: [], secure: true, mainPort: 3200)])
        try check("The plan copies every .env and clones vendor and node_modules beside their manifests",
                  plan.copy == [".env", "web/.env"] && plan.clone == ["vendor", "web/node_modules"])
        try check("The plan maps each main domain to the worktree's",
                  plan.replacements["app.test"] == "app-feat-a.test" && plan.replacements["app-admin.test"] == "app-admin-feat-a.test"
                  && plan.replacements["app-web.test"] == "app-web-feat-a.test")
        try fm.createDirectory(at: repo.root.appendingPathComponent("web"), withIntermediateDirectories: true)
        try Data(#"{"scripts":{"dev":"vite"}}"#.utf8).write(to: repo.root.appendingPathComponent("web/package.json"))
        let bare = temp.appendingPathComponent("Bare", isDirectory: true)
        try fm.createDirectory(at: bare, withIntermediateDirectories: true)
        try check("Sites and apps the worktree lacks are left out",
                  plan.available(in: repo.root) == plan && plan.available(in: bare).sites.count == 1
                  && plan.available(in: bare).processes.isEmpty)
        var mainRefused = false
        do { _ = try WorktreeEnvironment(root: mainRoot, main: mainRoot, plan: plan, yerd: yerd).provision(ports: [:]) } catch { mainRefused = true }
        try check("The main checkout is never provisioned", mainRefused)
        calls.removeAll()
        let environment = WorktreeEnvironment(root: repo.root, main: mainRoot, plan: plan, yerd: yerd)
        let record = try environment.provision(ports: ["app-web": 4200])
        let worktreeEnv = try String(contentsOf: repo.root.appendingPathComponent(".env"), encoding: .utf8)
        try check("Copied .env files point at the worktree's domains and keep every other value",
                  EnvFile.value(of: "APP_URL", in: worktreeEnv) == "https://app-feat-a.test"
                  && EnvFile.value(of: "SESSION_DOMAIN", in: worktreeEnv) == ".app-feat-a.test"
                  && EnvFile.value(of: "ADMIN", in: worktreeEnv) == "https://app-admin-feat-a.test"
                  && EnvFile.value(of: "OTHER", in: worktreeEnv) == "https://other.test" && EnvFile.value(of: "SECRET", in: worktreeEnv) == "s")
        var info = stat(); stat(repo.root.appendingPathComponent(".env").path, &info)
        try check("Env file permissions survive", info.st_mode & 0o777 == 0o640)
        let webEnv = try String(contentsOf: repo.root.appendingPathComponent("web/.env"), encoding: .utf8)
        try check("An app's own .env gets the worktree domains and its new port",
                  EnvFile.value(of: "API", in: webEnv) == "https://api.app-feat-a.test" && EnvFile.value(of: "VITE_PORT", in: webEnv) == "4200"
                  && EnvFile.value(of: "OTHER_PORT", in: webEnv) == "9999")
        try check("Dependency folders are cloned from the main checkout",
                  try String(contentsOf: repo.root.appendingPathComponent("vendor/pkg/a.php"), encoding: .utf8) == "dep\n"
                  && fm.fileExists(atPath: repo.root.appendingPathComponent("web/node_modules/lib/index.js").path))
        try check("The Yerd site is linked with PHP, HTTPS and its domains, and the app gets a proxy on its port",
                  calls == [["link", "app-feat-a", repo.root.path], ["use", "app-feat-a", "8.4"], ["secure", "app-feat-a"],
                            ["domain", "add", "app-feat-a", "*.app-feat-a.test"], ["domain", "add", "app-feat-a", "app-admin-feat-a.test"],
                            ["proxy", "add", "app-web-feat-a", "http://127.0.0.1:4200"], ["secure", "app-web-feat-a"]])
        try check("The record keeps what to tear down",
                  record.sites == ["app-feat-a"] && record.proxies == ["app-web-feat-a"] && record.domain == "app-feat-a"
                  && record.ports == ["app-web": 4200])
        try Data("x\n".utf8).write(to: repo.root.appendingPathComponent("marker"))
        calls.removeAll()
        _ = try environment.provision(ports: ["app-web": 4200], previous: record)
        try check("Setting up again first removes the previous site and proxy, and keeps the worktree's files",
                  calls.prefix(2) == [["unlink", "app-feat-a"], ["proxy", "remove", "app-web-feat-a"]]
                  && fm.fileExists(atPath: repo.root.appendingPathComponent("marker").path)
                  && EnvFile.value(of: "APP_URL", in: try String(contentsOf: repo.root.appendingPathComponent(".env"), encoding: .utf8)) == "https://app-feat-a.test")
        calls.removeAll()
        try check("Teardown unlinks the sites and removes the proxies",
                  environment.teardown(record).isEmpty && calls == [["unlink", "app-feat-a"], ["proxy", "remove", "app-web-feat-a"]])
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
        try check("A task name becomes a worktree folder next to the main checkout",
                  NewWorkspace.folder(for: URL(fileURLWithPath: "/code/app"), name: "Fix refund rounding!").path
                  == "/code/app-worktrees/fix-refund-rounding")
        let created = try NewWorkspace.create(from: repo.root, name: "Fix refund rounding")
        let createdRepo = try GitRepository(folder: created)
        try check("New Workspace creates the worktree and a branch named after the task, from the current branch",
                  created.lastPathComponent == "fix-refund-rounding" && created.deletingLastPathComponent().lastPathComponent == "env-main-worktrees"
                  && createdRepo.branch() == "fix-refund-rounding"
                  && (try GitRepository.call(created, ["rev-parse", "HEAD"]).line) == (try GitRepository.call(repo.root, ["rev-parse", "HEAD"]).line))
        let again = try NewWorkspace.make(from: repo.root, name: "fix refund rounding")
        try check("A task whose worktree exists reopens it", !again.created && again.folder == created && again.branch == "fix-refund-rounding")
        let stray = NewWorkspace.folder(for: main, name: "Stray folder")
        try FileManager.default.createDirectory(at: stray, withIntermediateDirectories: true)
        var strayRefused = false
        do { _ = try NewWorkspace.make(from: repo.root, name: "Stray folder") } catch { strayRefused = true }
        try check("A folder that is not a worktree of the repository is refused", strayRefused)
        try? FileManager.default.removeItem(at: stray)
        func git(_ args: String...) throws { _ = try GitRepository.call(repo.root, ["-c", "user.name=T", "-c", "user.email=t@example.invalid"] + args) }
        try git("branch", "feature/refunds")
        let typed = try NewWorkspace.make(from: repo.root, name: "feature/refunds")
        try check("An existing branch typed as the name becomes the workspace",
                  typed.created && !typed.newBranch && typed.branch == "feature/refunds"
                  && typed.folder.lastPathComponent == "feature-refunds" && (try GitRepository(folder: typed.folder)).branch() == "feature/refunds")
        let elsewhere = repo.root.deletingLastPathComponent().appendingPathComponent("elsewhere-\(UUID().uuidString.prefix(6))")
        try git("worktree", "add", "-b", "busy-branch", elsewhere.path)
        let busy = try NewWorkspace.make(from: repo.root, name: "busy-branch")
        try check("A branch another worktree has reuses that worktree",
                  !busy.created && busy.folder.resolvingSymlinksInPath().path == elsewhere.resolvingSymlinksInPath().path)
        let gone = repo.root.deletingLastPathComponent().appendingPathComponent("gone-\(UUID().uuidString.prefix(6))")
        try git("worktree", "add", "-b", "orphaned-branch", gone.path)
        try FileManager.default.removeItem(at: gone)
        let revived = try NewWorkspace.make(from: repo.root, name: "orphaned-branch")
        try check("The branch of a deleted worktree is freed and becomes the workspace",
                  revived.created && revived.branch == "orphaned-branch" && (try GitRepository(folder: revived.folder)).branch() == "orphaned-branch")
        var mainBranchRefused = false
        do { _ = try NewWorkspace.make(from: repo.root, name: try GitRepository(folder: main).branch()) } catch { mainBranchRefused = error.localizedDescription.contains("main checkout") }
        try check("The main checkout's branch is refused with a reason", mainBranchRefused)
        try git("remote", "add", "origin", "/nonexistent/origin.git")
        try git("update-ref", "refs/remotes/origin/remote-only", "HEAD")
        let remote = try NewWorkspace.make(from: repo.root, name: "remote-only")
        try check("A branch only on origin is checked out tracking it",
                  remote.newBranch && remote.base == "origin/remote-only"
                  && (try GitRepository.call(remote.folder, ["rev-parse", "--abbrev-ref", "@{upstream}"]).line) == "origin/remote-only")
        _ = try GitRepository.call(repo.root, ["worktree", "remove", created.path])
        try check("An existing branch is checked out instead of created again",
                  try GitRepository(folder: NewWorkspace.create(from: repo.root, name: "Fix refund rounding")).branch() == "fix-refund-rounding")
        let head = try GitRepository.call(repo.root, ["rev-parse", "HEAD"]).line
        let based = try NewWorkspace.make(from: repo.root, name: "From a commit", base: head)
        try check("A new workspace can start from a given commit, without tracking it",
                  based.newBranch && based.base == head && based.folder.lastPathComponent == "from-a-commit"
                  && (try? GitRepository.call(based.folder, ["rev-parse", "--abbrev-ref", "@{upstream}"])) == nil)
        var refusedNames = 0
        for (name, base) in [("Bad base", "no-such-branch"), ("Option base", "--orphan"), ("!!!", nil)] {
            do { _ = try NewWorkspace.make(from: repo.root, name: name, base: base) } catch { refusedNames += 1 }
        }
        try check("Unknown or option-like bases and names without letters are refused", refusedNames == 3
                  && !FileManager.default.fileExists(atPath: NewWorkspace.folder(for: main, name: "Bad base").path))
        let saved = try JSONDecoder().decode(EnvironmentRecord.self, from: JSONEncoder().encode(record))
        try check("Environment records round-trip through JSON", saved == record)
    }

    static func terminalTextChecks() throws {
        try check("Terminals get a UTF-8 locale when Hiterminal has none, preferring the person's region",
                  TerminalText.lang(environment: [:], locale: "en_ID", available: { _ in false }) == "en_US.UTF-8"
                  && TerminalText.lang(environment: [:], locale: "de_DE@calendar=gregorian", available: { $0 == "de_DE.UTF-8" }) == "de_DE.UTF-8"
                  && TerminalText.lang(environment: [:], locale: "zh_Hans_CN", available: { $0 == "zh_CN.UTF-8" }) == "zh_CN.UTF-8")
        try check("A locale the person already set is kept",
                  TerminalText.lang(environment: ["LANG": "fr_FR.UTF-8"], locale: "en_US", available: { _ in true }) == nil
                  && TerminalText.lang(environment: ["LC_ALL": "C"], locale: "en_US", available: { _ in true }) == nil
                  && TerminalText.lang(environment: ["LANG": ""], locale: "en_US", available: { _ in false }) == "en_US.UTF-8")
        try check("Dropped files type escaped paths, links type their address",
                  TerminalText.dropped([URL(fileURLWithPath: "/Users/a/My Shot (1).png"), URL(fileURLWithPath: "/tmp/plain.txt"),
                                        URL(string: "https://example.com/a?b=1")!])
                  == "/Users/a/My\\ Shot\\ \\(1\\).png /tmp/plain.txt https://example.com/a?b=1 "
                  && TerminalText.dropped([]) == nil)
        try check("Clicked terminal links open only web addresses",
                  TerminalText.webAddress("https://github.com/a/b/pull/1?x=1#y")?.host == "github.com"
                  && TerminalText.webAddress("http://dashboard.hitpay.test/")?.host == "dashboard.hitpay.test"
                  && TerminalText.webAddress("file:///Applications/Calculator.app") == nil
                  && TerminalText.webAddress("javascript:alert(1)") == nil
                  && TerminalText.webAddress("https://") == nil && TerminalText.webAddress(nil) == nil)
    }

    static func syntaxChecks() throws {
        func kinds(_ line: String, _ language: CodeLanguage, _ state: inout HighlightState) -> [String] {
            SyntaxHighlighter.tokens(line, language, &state).map { token in
                "\((line as NSString).substring(with: token.range))=\(token.kind)"
            }
        }
        var state = HighlightState()
        try check("Languages come from the file name",
                  CodeLanguage.detect("app/Models/User.php") == .php && CodeLanguage.detect("a/B.vue") == .vue
                  && CodeLanguage.detect("x.tsx") == .typescript && CodeLanguage.detect("src/main.rs") == .rust
                  && CodeLanguage.detect("composer.lock") == .json && CodeLanguage.detect("Cargo.lock") == nil
                  && CodeLanguage.detect("README") == nil)
        try check("PHP keywords, variables, strings, calls, types and comments are found",
                  kinds("public function store(Request $request) { return 'ok'; } // done", .php, &state)
                  == ["public=keyword", "function=keyword", "store=function", "Request=type", "$request=variable",
                      "return=keyword", "'ok'=string", "// done=comment"])
        state = HighlightState()
        _ = kinds("const a = 1 /* starts", .typescript, &state)
        try check("A block comment carries to the next line", state.comment == "*/"
                  && kinds("still */ let b", .typescript, &state) == ["still */=comment", "let=keyword"] && state.comment == nil)
        state = HighlightState()
        _ = kinds("const s = `multi", .javascript, &state)
        try check("A template string carries to the next line", state.quote == "`"
                  && kinds("line ${x}` + 2", .javascript, &state) == ["line ${x}`=string", "2=number"])
        state = HighlightState()
        try check("Rust lifetimes, chars, macros and suffixed numbers are found",
                  kinds("fn f<'a>(c: char) { println!(\"{}\", 'x'); let n = 0u64; }", .rust, &state)
                  == ["fn=keyword", "f=function", "'a=type", "char=keyword", "println=function", "\"{}\"=string",
                      "'x'=string", "let=keyword", "0u64=number"])
        state = HighlightState()
        let template = kinds("<button class=\"btn\" :disabled=\"busy\" @click=\"pay\">{{ total }}</button>", .vue, &state)
        try check("Vue templates color tags, attributes, values and interpolations",
                  template == ["<button=tag", "class=attribute", "\"btn\"=string", ":disabled=attribute", "\"busy\"=string",
                               "@click=attribute", "\"pay\"=string", ">=tag", "{{=punctuation", "}}=punctuation", "</button=tag", ">=tag"])
        state = HighlightState()
        _ = kinds("<script setup lang=\"ts\">", .vue, &state)
        try check("A Vue script block is colored as TypeScript until it closes",
                  state.section == .script && kinds("const x: number = 1", .vue, &state) == ["const=keyword", "number=keyword", "1=number"]
                  && kinds("</script>", .vue, &state) == ["</script=tag", ">=tag"] && state.section == .markup)
        state = HighlightState()
        _ = kinds("<div", .vue, &state)
        try check("A tag's attributes continue on the next line",
                  state.inTag && kinds("  class=\"a\">", .vue, &state) == ["class=attribute", "\"a\"=string", ">=tag"] && !state.inTag)
        state = HighlightState()
        try check("JSON keys and values are told apart",
                  kinds("{\"name\": \"x\", \"ok\": true, \"n\": 2}", .json, &state)
                  == ["\"name\"=attribute", "\"x\"=string", "\"ok\"=attribute", "true=keyword", "\"n\"=attribute", "2=number"])
    }

    static func tunnelChecks() throws {
        var map = TunnelMap(domain: "example.dev", tld: "test", sites: [
            TunnelSite(domains: ["hitpay-feat-a.test", "*.hitpay-feat-a.test"], secure: true),
            TunnelSite(domains: ["studio-feat-a.test"], secure: false)
        ])
        try check("Local hosts get one label under the tunnel domain",
                  map.publicHost(for: "dashboard.hitpay-feat-a.test") == "dashboard--hitpay-feat-a.example.dev"
                  && map.publicHost(for: "hitpay-feat-a.test") == "hitpay-feat-a.example.dev"
                  && map.publicHost(for: "a--b.test") == nil && map.publicHost(for: "x.localhost") == nil)
        try check("Public hosts route to connected sites, wildcards included",
                  map.route("dashboard--hitpay-feat-a.example.dev").map { "\($0.host) \($0.secure)" } == "dashboard.hitpay-feat-a.test true"
                  && map.route("studio-feat-a.example.dev")?.secure == false
                  && map.route("a--b--hitpay-feat-a.example.dev") == nil
                  && map.route("hitpay.example.dev") == nil && map.route("x.y.example.dev") == nil)
        try check("Page text and redirects use the public hosts over HTTPS",
                  map.toPublic("<a href=\"http://studio-feat-a.test/x\">https://api.hitpay-feat-a.test/v1</a> ok@hitpay-feat-a.test hitpay-feat-a.testing")
                  == "<a href=\"https://studio-feat-a.example.dev/x\">https://api--hitpay-feat-a.example.dev/v1</a> ok@hitpay-feat-a.test hitpay-feat-a.testing")
        try check("Escaped JSON URLs are rewritten too",
                  map.toPublic(#"{"url":"https:\/\/hitpay-feat-a.test\/a"}"#) == #"{"url":"https:\/\/hitpay-feat-a.example.dev\/a"}"#)
        try check("Origin and Referer go back to local hosts",
                  map.toLocal("https://dashboard--hitpay-feat-a.example.dev/login") == "https://dashboard.hitpay-feat-a.test/login"
                  && map.toLocal("https://studio-feat-a.example.dev") == "http://studio-feat-a.test"
                  && map.toLocal("https://other.example.dev") == "https://other.example.dev")
        try check("Cookies for a site and its subdomains move to the tunnel domain",
                  map.cookieToPublic("s=1; Path=/; Domain=.hitpay-feat-a.test; Secure") == "s=1; Path=/; Domain=example.dev; Secure"
                  && map.cookieToPublic("s=1; Domain=.other.test") == "s=1; Domain=.other.test")
        try check("Public URLs list each site once, with wildcards marked",
                  map.publicURLs(for: map.sites) == ["https://hitpay-feat-a.example.dev", "https://*--hitpay-feat-a.example.dev",
                                                     "https://studio-feat-a.example.dev"])
        let request = HTTPHead(Data("GET /a HTTP/1.1\r\nHost: dashboard--hitpay-feat-a.example.dev\r\nAccept-Encoding: gzip\r\nOrigin: https://hitpay-feat-a.example.dev\r\nConnection: keep-alive".utf8))!
        let local = HTTPHead.localRequest(request, host: "dashboard.hitpay-feat-a.test", map: map)
        try check("Requests reach Yerd with the local host, one per connection and unencoded",
                  local.value("host") == "dashboard.hitpay-feat-a.test" && local.value("Accept-Encoding") == nil
                  && local.value("Connection") == "close" && local.value("Origin") == "https://hitpay-feat-a.test"
                  && local.value("X-Forwarded-Proto") == "https")
        let upgrade = HTTPHead(Data("GET /ws HTTP/1.1\r\nHost: a\r\nUpgrade: websocket\r\nConnection: Upgrade".utf8))!
        try check("WebSocket upgrades keep their connection headers",
                  HTTPHead.localRequest(upgrade, host: "b.test", map: map).value("Connection") == "Upgrade")
        let response = HTTPHead(Data("HTTP/1.1 302 Found\r\nLocation: https://dashboard.hitpay-feat-a.test/home\r\nSet-Cookie: s=1; domain=.hitpay-feat-a.test\r\nContent-Type: text/html; charset=UTF-8".utf8))!
        let shown = HTTPHead.publicResponse(response, map: map)
        try check("Redirects and cookies point at the public hosts",
                  response.status == 302 && shown.value("location") == "https://dashboard--hitpay-feat-a.example.dev/home"
                  && shown.value("set-cookie") == "s=1; Domain=example.dev" && shown.hasRewritableBody)
        try check("Chunked bodies decode once complete",
                  HTTPHead.dechunk(Data("4\r\nWiki\r\n5;x=1\r\npedia\r\n0\r\n\r\n".utf8)) == Data("Wikipedia".utf8)
                  && HTTPHead.dechunk(Data("4\r\nWi".utf8)) == nil)
        try check("A message head ends at the empty line", HTTPHead.end(in: Data("GET / HTTP/1.1\r\nHost: a\r\n\r\nbody".utf8)) == 27)

        let tunnels = try Cloudflared.parseTunnels(Data("""
        2026-11-29T00:00:00Z INF Using cert
        [{"id":"t1","name":"zeta","created_at":"x","connections":[{"client_id":"c1","colo_name":"sin01"},{"client_id":"c1","colo_name":"sin02"}]},
         {"id":"t2","name":"alpha","created_at":"x","connections":[]}]
        """.utf8))
        try check("Tunnels parse after a log line, sorted by name, counting machines",
                  tunnels.map(\.name) == ["alpha", "zeta"] && tunnels[1].connectors == 1 && tunnels[0].connectors == 0)
        let config = """
        tunnel: t1
        credentials-file: /x/t1.json
        ingress:
          - hostname: runtime.example.dev
            service: http://127.0.0.1:9000
          - hostname: "*.example.dev"
            service: http://127.0.0.1:3100
            originRequest:
              noTLSVerify: true
          - service: http_status:404
        warp-routing:
          enabled: false
        """
        let rules = TunnelConfig.userRules(config, tunnel: tunnels[1])
        try check("The person's rules for the same tunnel are kept, without their catch-all",
                  rules.map { $0.hostname ?? "" } == ["runtime.example.dev", "*.example.dev"]
                  && rules[1].service == "http://127.0.0.1:3100" && rules[1].lines.count == 4
                  && TunnelConfig.userRules(config, tunnel: tunnels[0]).isEmpty)
        let made = TunnelConfig.make(tunnel: "t1", credentials: "/x/t1.json", domain: "example.dev", proxyPort: 4999, userRules: rules)
        try check("Hiterminal's rule takes the place of the person's wildcard, which becomes the fallback",
                  made.fallback == "http://127.0.0.1:3100"
                  && made.yaml.contains("  - hostname: runtime.example.dev\n    service: http://127.0.0.1:9000\n  - hostname: \"*.example.dev\"\n    service: http://127.0.0.1:4999\n  - service: http_status:404")
                  && !made.yaml.contains("3100") && made.yaml.contains("credentials-file: \"/x/t1.json\""))
        let fresh = TunnelConfig.make(tunnel: "t2", credentials: "/x/t2.json", domain: "other.dev", proxyPort: 4999, userRules: [])
        try check("A tunnel without rules of its own gets only Hiterminal's rule",
                  fresh.fallback == nil && fresh.yaml.contains("  - hostname: \"*.other.dev\"\n    service: http://127.0.0.1:4999\n  - service: http_status:404"))
        let apexed = TunnelConfig.make(tunnel: "t2", credentials: "/x/t2.json", domain: "other.dev", proxyPort: 4999, userRules: [], apex: true)
        try check("At the apex, the domain itself goes to the proxy too",
                  apexed.yaml.contains("  - hostname: other.dev\n    service: http://127.0.0.1:4999\n  - hostname: \"*.other.dev\""))

        var apex = TunnelMap(domain: "example.dev", tld: "test", sites: [
            TunnelSite(domains: ["hitpay-feat-a.test", "*.hitpay-feat-a.test"], secure: true, apex: true),
            TunnelSite(domains: ["studio-feat-a.test", "*.studio-feat-a.test"], secure: false)
        ])
        try check("The apex site's subdomains sit directly under the tunnel domain",
                  apex.apex == "hitpay-feat-a.test"
                  && apex.publicHost(for: "hitpay-feat-a.test") == "example.dev"
                  && apex.publicHost(for: "api.hitpay-feat-a.test") == "api.example.dev"
                  && apex.publicHost(for: "x.y.hitpay-feat-a.test") == "x--y--hitpay-feat-a.example.dev"
                  && apex.publicHost(for: "app--edit.studio-feat-a.test") == nil
                  && apex.publicHost(for: "studio-feat-a.test") == "studio-feat-a.example.dev")
        try check("Apex hosts route to the apex site, and other sites keep their own names",
                  apex.route("api.example.dev").map { "\($0.host) \($0.secure)" } == "api.hitpay-feat-a.test true"
                  && apex.route("example.dev")?.host == "hitpay-feat-a.test"
                  && apex.route("studio-feat-a.example.dev").map { "\($0.host) \($0.secure)" } == "studio-feat-a.test false"
                  && apex.route("x--studio-feat-a.example.dev")?.host == "x.studio-feat-a.test"
                  && apex.route("dashboard--hitpay-feat-a.example.dev")?.host == "dashboard.hitpay-feat-a.test"
                  && apex.route("a.b.example.dev") == nil)
        try check("A base domain baked into JavaScript becomes the tunnel domain",
                  apex.toPublic(#"{VITE_APP_DOMAIN:"hitpay-feat-a.test",u:"https://api.hitpay-feat-a.test/v1"}"#)
                  == #"{VITE_APP_DOMAIN:"example.dev",u:"https://api.example.dev/v1"}"#)
        try check("Origin at the apex goes back to the local hosts",
                  apex.toLocal("https://dashboard.example.dev/a") == "https://dashboard.hitpay-feat-a.test/a"
                  && apex.toLocal("https://example.dev") == "https://hitpay-feat-a.test")
        try check("Apex public URLs use the domain itself",
                  apex.publicURLs(for: [apex.sites[0]]) == ["https://example.dev", "https://*.example.dev"])
        apex.sites[0].apex = false
        try check("Without an apex site nothing changes",
                  apex.apex == nil && apex.route("api.example.dev") == nil && apex.publicHost(for: "api.hitpay-feat-a.test") == "api--hitpay-feat-a.example.dev")

        map.domain = ""
        try check("Nothing routes without a domain", map.route("hitpay-feat-a.") == nil && map.toPublic("hitpay-feat-a.test") == "hitpay-feat-a.test")
    }

    static func markdownChecks() throws {
        let html = MarkdownHTML.body("""
        # Title *one*
        ## Title one

        Text with **bold**, `a<b>`, ~~old~~ and [docs](docs/a.md#x).

        3. three
        4. four

        - [ ] todo
        - [x] done

        ```swift
        let a = 1 < 2
        ```

        | A | B |
        |:--|--:|
        | 1 | 2 |

        ![logo](img/logo.png)
        """)
        try check("Markdown headings get unique anchors", html.contains("<h1 id=\"title-one\">Title <em>one</em></h1>")
                  && html.contains("<h2 id=\"title-one-1\">"))
        try check("Markdown inline styles, code and links render",
                  html.contains("<strong>bold</strong>") && html.contains("<code>a&lt;b&gt;</code>")
                  && html.contains("<del>old</del>") && html.contains("<a href=\"docs/a.md#x\">docs</a>"))
        try check("Markdown ordered lists keep their start number", html.contains("<ol start=\"3\"><li><p>three</p></li>"))
        try check("Markdown task lists render checkboxes",
                  html.contains("<input type=\"checkbox\" disabled> todo") && html.contains("disabled checked> done"))
        try check("Markdown code blocks are escaped and keep their language",
                  html.contains("<pre data-language=\"swift\"><code>let a = 1 &lt; 2</code></pre>"))
        try check("Markdown tables keep column alignment",
                  html.contains("<th>A</th><th style=\"text-align:right\">B</th>") && html.contains("<td style=\"text-align:right\">2</td>"))
        try check("Markdown images keep relative paths", html.contains("<img src=\"img/logo.png\" alt=\"logo\">"))
        let page = MarkdownHTML.page("x", title: "<a>")
        try check("The Markdown page blocks scripts and escapes its title",
                  page.contains("default-src 'none'") && !page.contains("script-src") && page.contains("<title>&lt;a&gt;</title>"))
        try check("Markdown files are recognised by extension",
                  MarkdownHTML.isMarkdown("docs/README.MD") && MarkdownHTML.isMarkdown("a.markdown") && !MarkdownHTML.isMarkdown("a.txt"))
    }

    static func taskChecks(temp: URL) throws {
        let base = temp.appendingPathComponent("tasks", isDirectory: true).resolvingSymlinksInPath()
        let remote = base.appendingPathComponent("backend.git"), seed = base.appendingPathComponent("seed")
        let frontend = base.appendingPathComponent("frontend"), backend = base.appendingPathComponent("backend")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        @discardableResult func git(_ cwd: URL, _ args: String...) throws -> String {
            try GitRepository.call(cwd, ["-c", "user.name=F", "-c", "user.email=f@example.invalid", "-c", "commit.gpgSign=false",
                                         "-c", "core.hooksPath=/dev/null", "-c", "core.excludesFile=/dev/null"] + args).line
        }
        try git(base, "init", "-q", "--bare", "-b", "main", remote.path)
        try git(base, "clone", "-q", remote.path, seed.path)
        try Data("api\n".utf8).write(to: seed.appendingPathComponent("api"))
        try git(seed, "add", "."); try git(seed, "commit", "-qm", "Base"); try git(seed, "push", "-q", "-u", "origin", "main")
        try git(base, "clone", "-q", remote.path, backend.path)
        try git(backend, "switch", "-q", "-c", "someone-else")
        try Data("local\n".utf8).write(to: backend.appendingPathComponent("local")); try git(backend, "add", ".")
        try git(backend, "commit", "-qm", "Local work")
        try git(base, "init", "-q", "-b", "main", frontend.path)
        try git(frontend, "commit", "-q", "--allow-empty", "-m", "Base")
        try git(frontend, "config", "core.excludesFile", "/dev/null") // Your global ignore file must not hide the settings file.
        let task = try NewWorkspace.create(from: frontend, name: "Fix refund")

        try check("A linked worktree names its task, and a main checkout names none",
                  TaskWorktree.task(of: task) == "fix-refund" && TaskWorktree.task(of: frontend) == nil)
        let mains = [frontend.path, backend.path]
        try check("Repositories are found by folder name, ignoring case, or by path",
                  try TaskWorktree.repository(named: "Backend", among: mains) == backend.path
                  && TaskWorktree.repository(named: backend.path + "/", among: mains) == backend.path
                  && TaskWorktree.repository(named: task.path, among: mains) == frontend.path)
        var unknown = ""
        do { _ = try TaskWorktree.repository(named: "mobile", among: mains) } catch { unknown = error.localizedDescription }
        try check("An unknown repository lists the ones in Projects", unknown.contains("frontend, backend"))
        try check("New task worktrees start from the remote's default branch, not the checked-out branch",
                  TaskWorktree.base(of: backend) == "origin/main")

        let made = try TaskWorktree.ensure(task: "fix-refund", in: backend)
        let worktree = try GitRepository(folder: made.folder)
        try check("The task gets its own worktree and branch in the other repository, from origin/main",
                  made.created && made.base == "origin/main" && made.folder.path == backend.path + "-worktrees/fix-refund"
                  && worktree.branch() == "fix-refund"
                  && (try git(made.folder, "rev-parse", "HEAD")) == (try git(backend, "rev-parse", "origin/main"))
                  && !FileManager.default.fileExists(atPath: made.folder.appendingPathComponent("local").path))
        try check("The task branch does not track the default branch, so a push cannot land on main",
                  (try? git(made.folder, "rev-parse", "--abbrev-ref", "fix-refund@{upstream}")) == nil)
        let again = try TaskWorktree.ensure(task: "fix-refund", in: backend)
        try check("Asking again reuses the worktree", !again.created && again.folder == made.folder)
        let stray = backend.path + "-worktrees/add-export"
        try FileManager.default.createDirectory(atPath: stray, withIntermediateDirectories: true)
        var refused = false
        do { _ = try TaskWorktree.ensure(task: "add-export", in: backend) } catch { refused = true }
        try check("A folder in the way that is not the task's worktree is refused", refused)

        let settings = task.appendingPathComponent(TaskWorktree.settingsPath)
        try FileManager.default.createDirectory(at: settings.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"model":"opus","permissions":{"allow":["Bash(ls)"]}}"#.utf8).write(to: settings)
        try TaskWorktree.grantAccess(to: [made.folder.path], from: task)
        try TaskWorktree.grantAccess(to: [made.folder.path], from: task)
        func json() throws -> [String: Any] { try JSONSerialization.jsonObject(with: Data(contentsOf: settings)) as? [String: Any] ?? [:] }
        let granted = try json(), permissions = granted["permissions"] as? [String: Any]
        try check("Access lists the worktree once as an additional directory and keeps the other settings",
                  granted["model"] as? String == "opus" && permissions?["allow"] as? [String] == ["Bash(ls)"]
                  && permissions?["additionalDirectories"] as? [String] == [made.folder.path])
        try check("The local settings file is kept out of Git",
                  try git(task, "status", "--porcelain").isEmpty)
        try TaskWorktree.revokeAccess(to: [made.folder.path], from: task)
        try check("Revoking access removes only that directory",
                  try (json()["permissions"] as? [String: Any])?.keys.sorted() == ["allow"] && json()["model"] as? String == "opus")
        try Data("not json".utf8).write(to: settings)
        var untouched = false
        do { try TaskWorktree.grantAccess(to: [made.folder.path], from: task) } catch { untouched = true }
        try check("Settings that are not JSON are left alone",
                  untouched && (try String(contentsOf: settings, encoding: .utf8)) == "not json")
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
        try updateChecks(temp: temp)
        try taskChecks(temp: temp)
        try markdownChecks()
        try tunnelChecks()
        try syntaxChecks()
        try terminalTextChecks()
        print("\(checks) core checks passed")
    }
}
