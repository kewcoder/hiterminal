import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var workspace: Workspace!
    private var separateWindows: [URL: Workspace] = [:]
    private var workspaceCommands: [NSMenuItem] = []
    private weak var activeWorkspace: Workspace?
    private var terminalIPC: TerminalIPC?

    private func bind(_ target: Workspace) {
        target.openInNewWindow = { [weak self, weak target] folder in
            guard let self, let target else { return }
            self.openSeparate(folder, from: target)
        }
        target.didBecomeKey = { [weak self, weak target] in
            guard let target else { return }
            self?.activateCommands(for: target)
        }
    }

    private func activateCommands(for target: Workspace) {
        activeWorkspace = target
        for item in workspaceCommands { item.target = target }
    }

    private func openSeparate(_ folder: URL, from source: Workspace) {
        do {
            let repo = try GitRepository(folder: folder)
            if let existing = separateWindows[repo.root] {
                existing.present(restore: false)
                return
            }
            workspace.rememberProject(repo.root)
            let target = Workspace(separate: true)
            separateWindows[repo.root] = target
            bind(target)
            target.didClose = { [weak self, weak target] in
                guard let self else { return }
                self.separateWindows.removeValue(forKey: repo.root)
                if self.activeWorkspace === target { self.activateCommands(for: self.workspace) }
            }
            target.window.cascadeTopLeft(from: NSPoint(x: source.window.frame.minX, y: source.window.frame.maxY))
            target.open(repo)
            target.present(restore: false)
        } catch {
            let alert = NSAlert(error: error)
            alert.beginSheetModal(for: source.window)
        }
    }
    private func handleTerminalRequest(_ request: TerminalRequest, repo: GitRepository) -> TerminalResponse {
        do {
            let workspaces = [workspace!] + Array(separateWindows.values)
            switch request.action {
            case "run_in_terminal":
                try TerminalMCP.validateCommand(request.command, title: request.title)
                guard let command = request.command else { throw WorkspaceError("Missing terminal command.") }
                let target = separateWindows[repo.root] ?? workspace!
                let title = request.title?.trimmingCharacters(in: .whitespacesAndNewlines)
                guard let record = target.runTerminalCommand(command, title: title?.isEmpty == false ? title : nil, in: repo) else {
                    throw WorkspaceError("Could not open a terminal for this worktree.")
                }
                return TerminalResponse(terminals: [record])
            case "list_terminals":
                return TerminalResponse(terminals: workspaces.flatMap { $0.commandRecords(at: repo.root) })
            case "read_terminal":
                guard let id = request.id, let tail = request.tailLines, (1...500).contains(tail),
                      let record = workspaces.lazy.compactMap({
                          $0.commandRecords(at: repo.root, id: id, tailLines: tail).first
                      }).first else {
                    throw WorkspaceError("No matching open terminal in this worktree.")
                }
                return TerminalResponse(terminals: [record])
            case "environment_status":
                guard let status = workspaces.lazy.compactMap({ $0.environmentStatus(at: repo.root) }).first else {
                    throw WorkspaceError("Open this worktree in Hiterminal first.")
                }
                return TerminalResponse(environment: status)
            case "read_process_log":
                guard let name = request.name, let tail = request.tailLines, (1...500).contains(tail) else {
                    throw WorkspaceError("Provide a process name and tail_lines between 1 and 500.")
                }
                let target = workspaces.first { $0.states[repo.root.path] != nil } ?? workspace!
                return TerminalResponse(text: try target.processLog(at: repo.root, name: name, lines: tail))
            case "restart_process":
                guard let name = request.name else { throw WorkspaceError("Provide a process name.") }
                let target = workspaces.first { $0.states[repo.root.path] != nil } ?? workspace!
                try target.restartProcess(at: repo.root, name: name)
                return TerminalResponse(environment: target.environmentStatus(at: repo.root))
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
        workspace.closeMainWindow = { [weak self] in
            guard let self else { return }
            if self.separateWindows.isEmpty { NSApp.terminate(nil) }
            else { self.workspace.window.orderOut(nil) }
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
        app.addItem(.separator()); command(app, "Quit Hiterminal", #selector(NSApplication.terminate(_:)), "q")
        let file = menu("File")
        command(file, "Open Project…", #selector(Workspace.openPanel), "o", target: workspace)
        command(file, "Open Project in New Window…", #selector(Workspace.openNewWindowPanel), target: workspace)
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
        let term = menu("Terminal")
        command(term, "New Claude Tab", #selector(Workspace.newClaude), "t", target: workspace)
        command(term, "New Shell Tab", #selector(Workspace.newShell), "t", target: workspace)
        term.items.last?.keyEquivalentModifierMask = [.command, .option]
        command(term, "Claude Chat History…", #selector(Workspace.claudeHistory), "y", target: workspace)
        command(term, "Split Right · Shell", #selector(Workspace.splitRight), "d", target: workspace)
        command(term, "Split Below · Shell", #selector(Workspace.splitBelow), "D", target: workspace)
        term.addItem(.separator())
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
            terminalIPC = try TerminalIPC { [weak self] request, repo in
                self?.handleTerminalRequest(request, repo: repo) ?? TerminalResponse(error: "Hiterminal is closing.")
            }
        } catch {
            NSLog("Hiterminal MCP: %@", error.localizedDescription)
        }
        NSApp.activate(ignoringOtherApps: true)
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { workspace.present(restore: false) }; return true
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if workspace?.hasDirtyDrafts == true || separateWindows.values.contains(where: { $0.hasDirtyDrafts }) {
            let alert = NSAlert(); alert.messageText = "Quit with unsaved file changes?"
            alert.informativeText = "Unsaved drafts are held in memory. Quitting discards them."
            alert.addButton(withTitle: "Keep Editing"); alert.addButton(withTitle: "Discard and Quit")
            if alert.runModal() != .alertSecondButtonReturn { return .terminateCancel }
        }
        return .terminateNow
    }
    func applicationWillTerminate(_ notification: Notification) {
        workspace?.shutdown(); separateWindows.values.forEach { $0.shutdown() }
    }
    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }
}

if CommandLine.arguments.dropFirst().first == "mcp" {
    TerminalMCP.serve()
    exit(0)
}

let application = NSApplication.shared
let delegate = AppDelegate()
application.setActivationPolicy(.regular)
application.delegate = delegate
application.run()
