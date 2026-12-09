import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var workspace: Workspace!
    private var workspaceCommands: [NSMenuItem] = []
    private weak var activeWorkspace: Workspace?
    private var terminalIPC: TerminalIPC?
    private var updateStatus: UpdateStatus?
    private var updating = false
    private var builtUpdate = false
    private var updateTimer: Timer?
    private let updateQueue = DispatchQueue(label: "Hiterminal.update", qos: .utility)

    private func bind(_ target: Workspace) {
        target.didBecomeKey = { [weak self, weak target] in
            guard let target else { return }
            self?.activateCommands(for: target)
        }
    }

    private func activateCommands(for target: Workspace) {
        activeWorkspace = target
        for item in workspaceCommands { item.target = target }
    }

    private func handleTerminalRequest(_ request: TerminalRequest, repo caller: GitRepository,
                                       reply: @escaping (TerminalResponse) -> Void) {
        switch request.action {
        case "list_projects":
            reply(TerminalResponse(repositories: workspace.repositoryRecords(for: caller.root)))
        case "create_task_worktree":
            workspace.createTaskWorktree(request.repo ?? "", for: caller.root) { result in
                switch result {
                case .success(let record): reply(TerminalResponse(repositories: [record]))
                case .failure(let error): reply(TerminalResponse(error: error.localizedDescription))
                }
            }
        case "create_workspace":
            workspace.createWorkspace(request.name ?? "", repo: request.repo, base: request.base, open: request.open ?? false,
                                      for: caller.root) { result in
                switch result {
                case .success(let record): reply(TerminalResponse(repositories: [record]))
                case .failure(let error): reply(TerminalResponse(error: error.localizedDescription))
                }
            }
        default:
            reply(handleTerminalRequest(request, repo: caller))
        }
    }

    private func handleTerminalRequest(_ request: TerminalRequest, repo caller: GitRepository) -> TerminalResponse {
        do {
            // With repo, the tool acts on this task's worktree in that repository.
            let repo = try request.repo.map { try workspace.taskWorktree(in: $0, for: caller.root) } ?? caller
            let workspaces = workspace.allWindows
            let owner = workspace.owner(of: repo.root.path)
            workspace.touch(repo.root)
            switch request.action {
            case "run_in_terminal":
                try TerminalMCP.validateCommand(request.command, title: request.title)
                guard let command = request.command else { throw WorkspaceError("Missing terminal command.") }
                let target = owner
                let title = request.title?.trimmingCharacters(in: .whitespacesAndNewlines)
                guard let record = target.runTerminalCommand(command, title: title?.isEmpty == false ? title : nil, in: repo) else {
                    throw WorkspaceError("Could not open a terminal for this worktree.")
                }
                return TerminalResponse(terminals: [record])
            case "list_terminals":
                return TerminalResponse(terminals: workspaces.flatMap { $0.terminalRecords(at: repo.root) })
            case "read_terminal":
                guard let id = request.id, let tail = request.tailLines, (1...500).contains(tail),
                      let record = workspaces.lazy.compactMap({
                          $0.commandRecords(at: repo.root, id: id, tailLines: tail).first
                      }).first else {
                    throw WorkspaceError("No matching open terminal in this worktree.")
                }
                return TerminalResponse(terminals: [record])
            case "close_terminal":
                guard let id = request.id else { throw WorkspaceError("Provide the terminal_id from run_in_terminal or list_terminals.") }
                guard let window = workspaces.first(where: { !$0.commandRecords(at: repo.root, id: id).isEmpty }) else {
                    throw WorkspaceError("No matching command terminal in this worktree. list_terminals shows the open ones.")
                }
                return TerminalResponse(terminals: [try window.closeTerminal(at: repo.root, id: id)])
            case "environment_status":
                guard let status = workspaces.lazy.compactMap({ $0.environmentStatus(at: repo.root) }).first else {
                    throw WorkspaceError("Open this worktree in Hiterminal first.")
                }
                return TerminalResponse(environment: status)
            case "read_process_log":
                guard let name = request.name, let tail = request.tailLines, (1...500).contains(tail) else {
                    throw WorkspaceError("Provide a process name and tail_lines between 1 and 500.")
                }
                return TerminalResponse(text: try owner.processLog(at: repo.root, name: name, lines: tail))
            case "restart_process":
                guard let name = request.name else { throw WorkspaceError("Provide a process name.") }
                try owner.restartProcess(at: repo.root, name: name)
                return TerminalResponse(environment: owner.environmentStatus(at: repo.root))
            default:
                throw WorkspaceError("Unknown terminal action.")
            }
        } catch {
            return TerminalResponse(error: error.localizedDescription)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        workspace = Workspace()
        bind(workspace)
        workspace.onSeparateWindow = { [weak self] window in self?.bind(window) }
        workspace.closeMainWindow = { [weak self] in
            guard let self else { return }
            if self.workspace.separateWindows.isEmpty { NSApp.terminate(nil) } else { self.workspace.window.orderOut(nil) }
        }
        let main = NSMenu()
        func menu(_ name: String) -> NSMenu {
            let item = NSMenuItem(); main.addItem(item); let child = NSMenu(title: name); item.submenu = child; return child
        }
        func command(_ menu: NSMenu, _ name: String, _ action: Selector, _ key: String = "", target: AnyObject? = nil) {
            let item = menu.addItem(withTitle: name, action: action, keyEquivalent: key); item.target = target
            if target is Workspace { workspaceCommands.append(item) }
        }
        let app = menu("Hiterminal")
        command(app, "About Hiterminal", #selector(NSApplication.orderFrontStandardAboutPanel(_:)))
        command(app, "Check for Updates…", #selector(checkForUpdatesNow), target: self)
        app.addItem(.separator()); command(app, "Quit Hiterminal", #selector(NSApplication.terminate(_:)), "q")
        let file = menu("File")
        command(file, "Open Project…", #selector(Workspace.openPanel), "o", target: workspace)
        command(file, "New Workspace…", #selector(Workspace.newWorkspace), "N", target: workspace)
        command(file, "Save File", #selector(Workspace.saveFile), "s", target: workspace)
        let edit = menu("Edit")
        for (name, action, key) in [("Undo", "undo:", "z"), ("Redo", "redo:", "Z"), ("Cut", "cut:", "x"),
                                    ("Copy", "copy:", "c"), ("Paste", "paste:", "v"), ("Select All", "selectAll:", "a")] {
            command(edit, name, NSSelectorFromString(action), key)
        }
        let view = menu("View")
        command(view, "Show or Hide Projects", #selector(Workspace.toggleProjects), target: workspace)
        command(view, "Toggle Diff", #selector(Workspace.toggleDiff), "1", target: workspace)
        command(view, "Toggle Files", #selector(Workspace.toggleFiles), "2", target: workspace)
        command(view, "Toggle Sites", #selector(Workspace.toggleSites), "3", target: workspace)
        command(view, "Toggle Markdown Preview", #selector(Workspace.toggleMarkdownPreview), "V", target: workspace)
        command(view, "Show or Hide Notes", #selector(Workspace.toggleNotes), "n", target: workspace)
        view.items.last?.keyEquivalentModifierMask = [.command, .option]
        let term = menu("Terminal")
        command(term, "New Claude Tab", #selector(Workspace.newClaude), "t", target: workspace)
        command(term, "New Shell Tab", #selector(Workspace.newShell), "t", target: workspace)
        term.items.last?.keyEquivalentModifierMask = [.command, .option]
        command(term, "Claude Chat History…", #selector(Workspace.claudeHistory), "y", target: workspace)
        command(term, "Split Right · Shell", #selector(Workspace.splitRight), "d", target: workspace)
        command(term, "Split Below · Shell", #selector(Workspace.splitBelow), "D", target: workspace)
        term.addItem(.separator())
        command(term, "Show Tabs on Top or Right", #selector(Workspace.toggleTerminalTabs), "l", target: workspace)
        term.items.last?.keyEquivalentModifierMask = [.command, .option]
        command(term, "Previous Tab", #selector(Workspace.previousTab), "{", target: workspace)
        command(term, "Next Tab", #selector(Workspace.nextTab), "}", target: workspace)
        command(term, "Close Active Terminal", #selector(Workspace.closePane), "w", target: workspace)
        let windowMenu = menu("Window"); NSApp.windowsMenu = windowMenu
        command(windowMenu, "Minimize", #selector(NSWindow.performMiniaturize(_:)), "m")
        let help = menu("Help"); command(help, "Connect Claude in Chrome", #selector(Workspace.chromeInfo), target: workspace)
        NSApp.mainMenu = main
        let args = CommandLine.arguments
        let explicit = args.firstIndex(of: "--project").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
        workspace.present(restore: explicit == nil)
        if let explicit { workspace.open(URL(fileURLWithPath: explicit)) }
        do {
            terminalIPC = try TerminalIPC { [weak self] request, repo, reply in
                guard let self else { reply(TerminalResponse(error: "Hiterminal is closing.")); return }
                self.handleTerminalRequest(request, repo: repo, reply: reply)
            }
        } catch {
            NSLog("Hiterminal MCP: %@", error.localizedDescription)
        }
        NSApp.activate(ignoringOtherApps: true)
        workspace.onUpdate = { [weak self] in self?.startUpdate() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.checkForUpdates(quietly: true) }
        let timer = Timer(timeInterval: 6 * 60 * 60, repeats: true) { [weak self] _ in self?.checkForUpdates(quietly: true) }
        RunLoop.main.add(timer, forMode: .common)
        updateTimer = timer
    }

    // MARK: Updates from the source checkout

    @objc private func checkForUpdatesNow() { checkForUpdates(quietly: false) }

    private func checkForUpdates(quietly: Bool) {
        guard !updating, !builtUpdate else { return }
        let info = BuildInfo.current
        guard let source = info.sourceRoot, FileManager.default.fileExists(atPath: source.path) else {
            if !quietly { inform("Updates are unavailable", "This build does not know its source checkout. Build it with ./build.sh.") }
            return
        }
        updateQueue.async { [weak self] in
            let result = Result { try Updater.check(source: source, appCommit: info.commit) }
            DispatchQueue.main.async {
                guard let self else { return }
                switch result {
                case .success(let status):
                    self.updateStatus = status
                    if status.available {
                        let count = status.behind > 0 ? status.behind : status.commits.count
                        self.workspace.showUpdate("Update", detail: "\(count) new commit\(count == 1 ? "" : "s") on \(status.branch)")
                        if !quietly { self.startUpdate() }
                    } else {
                        self.workspace.showUpdate(nil)
                        if !quietly { self.inform("Hiterminal is up to date", "Built from the latest commit on \(status.branch).") }
                    }
                case .failure(let error):
                    if !quietly { self.inform("Could not check for updates", error.localizedDescription) }
                }
            }
        }
    }

    private func startUpdate() {
        if builtUpdate { confirmRestart(); return }
        guard !updating, let status = updateStatus, status.available, let source = BuildInfo.current.sourceRoot else { return }
        let alert = NSAlert()
        alert.messageText = status.behind > 0 ? "Update Hiterminal to the latest \(status.branch)?" : "Rebuild Hiterminal from its checkout?"
        alert.informativeText = (status.behind > 0 ? "Pulls and builds:\n" : "Builds:\n")
            + status.commits.prefix(10).joined(separator: "\n")
            + "\n\nYou can keep working while it builds."
        alert.addButton(withTitle: "Update"); alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        updating = true
        workspace.showUpdate("Updating…", detail: "Pulling and building in \(source.path)")
        let command = Updater.buildCommand(source: source, pull: status.behind > 0)
        updateQueue.async { [weak self] in
            let task = Process(), output = Pipe()
            task.executableURL = URL(fileURLWithPath: "/bin/zsh")
            task.arguments = ["-lc", command]
            task.standardOutput = output; task.standardError = output
            task.standardInput = FileHandle.nullDevice
            var log = Data()
            do {
                try task.run()
                log = output.fileHandleForReading.readDataToEndOfFile()
                task.waitUntilExit()
            } catch { log = Data(error.localizedDescription.utf8) }
            let ok = task.terminationStatus == 0 && FileManager.default.fileExists(atPath: source.appendingPathComponent("build/Hiterminal.app").path)
            DispatchQueue.main.async {
                guard let self else { return }
                self.updating = false
                if ok {
                    self.builtUpdate = true
                    self.workspace.showUpdate("Restart to Update", detail: "The new build is ready")
                    self.confirmRestart()
                } else {
                    self.workspace.showUpdate("Update", detail: "The last update failed")
                    let tail = String(decoding: log, as: UTF8.self).split(separator: "\n").suffix(15).joined(separator: "\n")
                    self.inform("The update failed", tail.isEmpty ? "The build exited with an error." : tail)
                }
            }
        }
    }

    private func confirmRestart() {
        guard let source = BuildInfo.current.sourceRoot else { return }
        let alert = NSAlert()
        alert.messageText = "Restart Hiterminal to finish updating?"
        alert.informativeText = "Terminals and worktree processes stop. Claude Code tabs resume their chats after the restart."
        alert.addButton(withTitle: "Restart Now"); alert.addButton(withTitle: "Later")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let target = Bundle.main.bundleURL
        let trash = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".Trash")
        let script = Updater.installScript(built: source.appendingPathComponent("build/Hiterminal.app"), target: target,
                                           pid: ProcessInfo.processInfo.processIdentifier, trash: trash)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("hiterminal-install-\(UUID().uuidString).sh")
        do {
            try Data(script.utf8).write(to: file)
            let helper = Process()
            helper.executableURL = URL(fileURLWithPath: "/bin/bash")
            helper.arguments = [file.path]
            helper.standardInput = FileHandle.nullDevice
            helper.standardOutput = FileHandle.nullDevice; helper.standardError = FileHandle.nullDevice
            try helper.run()
        } catch {
            inform("Could not install the update", error.localizedDescription); return
        }
        NSApp.terminate(nil)
    }

    private func inform(_ title: String, _ text: String) {
        let alert = NSAlert(); alert.messageText = title; alert.informativeText = text; alert.runModal()
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { workspace.present(restore: false) }; return true
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if workspace?.hasDirtyDrafts == true {
            let alert = NSAlert(); alert.messageText = "Quit with unsaved file changes?"
            alert.informativeText = "Unsaved drafts are held in memory. Quitting discards them."
            alert.addButton(withTitle: "Keep Editing"); alert.addButton(withTitle: "Discard and Quit")
            if alert.runModal() != .alertSecondButtonReturn { return .terminateCancel }
        }
        return .terminateNow
    }
    func applicationWillTerminate(_ notification: Notification) {
        workspace?.shutdown()
    }
    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }
}

if CommandLine.arguments.dropFirst().first == "mcp" {
    TerminalMCP.serve()
    exit(0)
}

// Claude Code then reads CLAUDE.md from the other repositories of a task, which it reaches as additional directories.
setenv("CLAUDE_CODE_ADDITIONAL_DIRECTORIES_CLAUDE_MD", "1", 0)
// Terminals, and the tools they run such as pbcopy, need a UTF-8 locale to copy and show non-ASCII text.
if let lang = TerminalText.lang() { setenv("LANG", lang, 0) }
let application = NSApplication.shared
let delegate = AppDelegate()
application.setActivationPolicy(.regular)
application.delegate = delegate
application.run()
