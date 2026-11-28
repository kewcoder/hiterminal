import AppKit
import WebKit

// Build as a separate bundle with its own preferences. Exercise the real AppKit
// workspace, renderer, PTYs and Git on a disposable repository.
@main final class WindowChecks: NSObject, NSApplicationDelegate {
    private var workspace: Workspace!
    private var results: [String] = []
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("CW-UI-\(UUID())")
    private var report: URL { Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("WindowChecks.log") }
    private func log(_ value: String) {
        results.append(value); try? Data((results.joined(separator: "\n") + "\n").utf8).write(to: report, options: .atomic)
    }
    private func check(_ value: Bool, _ message: String) throws {
        guard value else { throw WorkspaceError(message) }; log("PASS " + message)
    }
    static func main() {
        let app = NSApplication.shared, runner = WindowChecks()
        app.setActivationPolicy(.regular); app.delegate = runner
        withExtendedLifetime(runner) { app.run() }
    }
    func applicationDidFinishLaunching(_ note: Notification) {
        Task { @MainActor in
            do { try await run(); log("ALL WINDOW CHECKS PASSED") }
            catch { log("FAIL " + error.localizedDescription) }
            workspace?.shutdown(); try? FileManager.default.removeItem(at: folder)
            NSApp.terminate(nil)
        }
    }
    private func children<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        (view as? T).map { [$0] } ?? view.subviews.flatMap { children(type, in: $0) }
    }
    private func visible<T: NSView>(_ type: T.Type) -> [T] {
        children(type, in: workspace.window.contentView!).filter { !$0.isHiddenOrHasHiddenAncestor }
    }
    @MainActor private func wait(_ condition: () async throws -> Bool) async throws {
        for _ in 0..<100 {
            if try await condition() { return }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        throw WorkspaceError("Timed out after: " + (results.last ?? "starting"))
    }
    @MainActor private func screen(_ view: WKWebView) async -> String {
        let js = "document.querySelector('.xterm-rows')?.innerText || ''"
        return (try? await view.evaluateJavaScript(js)) as? String ?? ""
    }
    @MainActor private func send(_ text: String, to web: WKWebView) async throws {
        _ = try await web.callAsyncJavaScript("window.webkit.messageHandlers.pty.postMessage({kind:'input',text:input}); return true",
                                               arguments: ["input": text], in: nil, contentWorld: .page)
    }
    @MainActor private func drag(_ button: TerminalDragButton, to point: NSPoint) throws {
        guard let window = button.window else { throw WorkspaceError("Drag source has no window") }
        let start = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
        func mouse(_ type: NSEvent.EventType, at location: NSPoint) throws -> NSEvent {
            guard let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else {
                throw WorkspaceError("Could not construct drag event")
            }
            return event
        }
        let down = try mouse(.leftMouseDown, at: start)
        let moved = try mouse(.leftMouseDragged, at: point)
        let up = try mouse(.leftMouseUp, at: point)
        NSApp.postEvent(up, atStart: true)
        NSApp.postEvent(moved, atStart: true)
        button.mouseDown(with: down)
    }
    @MainActor private func run() async throws {
        guard Bundle.main.bundleIdentifier?.hasSuffix(".WindowTests") == true else { throw WorkspaceError("Use a test bundle.") }
        let fm = FileManager.default
        let root = folder.appendingPathComponent("Demo"), other = folder.appendingPathComponent("Review")
        let config = root.appendingPathComponent("services/web/.config")
        try fm.createDirectory(at: config, withIntermediateDirectories: true)
        try Data("Ready\n".utf8).write(to: root.appendingPathComponent("index.html"))
        try Data(".env*\n".utf8).write(to: root.appendingPathComponent(".gitignore"))
        let envFile = config.appendingPathComponent(".env.local")
        try Data("# Demo\nTITLE=\"One\"\n".utf8).write(to: envFile)
        _ = try GitRepository.call(root, ["init", "-b", "main"])
        _ = try GitRepository.call(root, ["add", "."])
        _ = try GitRepository.call(root, ["-c", "user.email=fixture@example.invalid", "-c", "user.name=Fixture",
            "-c", "commit.gpgSign=false", "-c", "core.hooksPath=/dev/null", "commit", "-m", "Demo"])
        _ = try GitRepository.call(root, ["worktree", "add", "-qb", "preview", other.path])
        let server = folder.appendingPathComponent("serve.py")
        let serverCode = """
        from http.server import HTTPServer, SimpleHTTPRequestHandler
        from pathlib import Path
        with HTTPServer(("127.0.0.1", 0), SimpleHTTPRequestHandler) as server:
            Path("../port").write_text(str(server.server_port))
            server.timeout = 8
            server.handle_request()
        """
        try Data(serverCode.utf8).write(to: server)
        let cli = folder.appendingPathComponent("claude-test")
        let fixture = "#!/bin/sh\nif [ -z \"${NO_COLOR+x}\" ]; then printf '\\033[38;2;218;119;86mFixture active [%s]\\033[0m\\n' \"$1\"; else echo \"Fixture active [$1]\"; fi\necho \"Args [$*]\"\nwhile IFS= read -r cmd; do\ncase \"$cmd\" in\nfinish) echo SESSION_FINISHED; exit 0;;\n*) echo \"Reply=$cmd\";;\nesac\ndone\n"
        try Data(fixture.utf8).write(to: cli); chmod(cli.path, 0o755)
        UserDefaults.standard.set(cli.path, forKey: "claudeExecutable")
        UserDefaults.standard.removeObject(forKey: "worktrees")
        UserDefaults.standard.removeObject(forKey: "activeWorktree")
        UserDefaults.standard.removeObject(forKey: "projectsHidden")
        setenv("NO_COLOR", "1", 1)
        setenv("CLAUDE_CONFIG_DIR", folder.appendingPathComponent("claude-config").path, 1)
        workspace = Workspace(); workspace.present(restore: false); workspace.open(root)
        try await wait { guard let web = self.visible(WKWebView.self).first else { return false }; return await self.screen(web).contains("Fixture active [--chrome]") }
        let first = visible(WKWebView.self)[0]
        let repoRoot = try GitRepository(folder: root).root
        func savedTabs() throws -> [SavedClaudeTab] {
            let records = try JSONDecoder().decode([Preferences].self, from: UserDefaults.standard.data(forKey: "worktrees") ?? Data("[]".utf8))
            return records.first { $0.path == repoRoot.path }?.claudeTabs ?? []
        }
        guard let session = try savedTabs().first?.session else { throw WorkspaceError("The new Claude tab was not saved") }
        try await wait { await self.screen(first).contains("Args [--chrome --session-id \(session)]") }
        try check(try savedTabs().count == 1 && UUID(uuidString: session) != nil,
                  "A new Claude tab starts its own session with --session-id and is saved")
        let appColor = """
        [...document.querySelectorAll('.xterm-rows span')].some(span =>
            span.textContent.includes('Fixture active') && getComputedStyle(span).color === 'rgb(218, 119, 86)')
        """
        try check((try? await first.evaluateJavaScript(appColor)) as? Bool == true,
                  "Embedded terminal renders CLI true color even when its launcher sets NO_COLOR")
        let workspaceWidth = workspace.window.contentView!.bounds.width - 191
        try check(abs(first.frame.width - workspaceWidth) <= 1 && first.frame.height > 100,
                  "Interactive terminal fills the window beside the sidebar")
        try await send("first-is-live\r", to: first)
        try await wait { await self.screen(first).contains("Reply=first-is-live") }
        try check(true, "Terminal input and output round-trip through xterm and PTY")
        workspace.newShell()
        try await wait { self.visible(WKWebView.self).count == 1 && self.visible(WKWebView.self)[0] !== first }
        let shell = visible(WKWebView.self)[0]
        try await wait { (try? await shell.evaluateJavaScript("!!window.cwTerminal")) as? Bool == true }
        try await send("printf 'UI_%s\\n' SHELL_OK\r", to: shell)
        try await wait { await self.screen(shell).contains("UI_SHELL_OK") }
        try check(true, "Independent login shell executes commands")
        workspace.window.contentView?.layoutSubtreeIfNeeded()
        guard let claudeTab = visible(TerminalDragButton.self).first(where: { $0.title == "Claude Code 1" }) else {
            throw WorkspaceError("Claude tab is missing")
        }
        guard let renameClaude = claudeTab.menu?.items.first, let renameClaudeAction = renameClaude.action else {
            throw WorkspaceError("Missing Claude tab rename action")
        }
        _ = NSApp.sendAction(renameClaudeAction, to: renameClaude.target, from: renameClaude)
        guard let renameSheet = workspace.window.attachedSheet,
              let nameField = children(NSTextField.self, in: renameSheet.contentView!).first(where: {
                  $0.accessibilityLabel() == "Tab name"
              }) else { throw WorkspaceError("Missing Claude tab rename sheet") }
        nameField.stringValue = "Planning session"
        workspace.window.endSheet(renameSheet, returnCode: .alertFirstButtonReturn)
        try await wait { self.visible(TerminalDragButton.self).contains { $0.title == "Planning session" } }
        workspace.window.contentView?.layoutSubtreeIfNeeded()
        let planningTab = visible(TerminalDragButton.self).first { $0.title == "Planning session" }!
        let shellEdge = shell.convert(NSPoint(x: 8, y: shell.bounds.midY), to: nil)
        try drag(planningTab, to: shellEdge)
        try await wait { self.visible(WKWebView.self).count == 2 }
        try check(first.convert(first.bounds, to: nil).midX < shell.convert(shell.bounds, to: nil).midX,
                  "Dragging a tab to the left edge moves its live terminal into a left split")
        workspace.window.contentView?.layoutSubtreeIfNeeded()
        guard let shellTab = visible(TerminalDragButton.self).first(where: { $0.title.hasPrefix("Shell 2") }),
              let grip = visible(TerminalDragButton.self).filter({ $0.toolTip?.hasPrefix("Drag this pane") == true })
                    .min(by: { $0.convert(.zero, to: nil).x < $1.convert(.zero, to: nil).x }) else {
            throw WorkspaceError("Split tab or drag grip is missing")
        }
        try drag(grip, to: shellTab.convert(NSPoint(x: 2, y: shellTab.bounds.midY), to: nil))
        try await wait { self.visible(WKWebView.self).count == 1 && self.visible(WKWebView.self).first === first }
        try await send("after-drag\r", to: first)
        try await wait { await self.screen(first).contains("Reply=after-drag") }
        try check(visible(TerminalDragButton.self).contains { $0.title == "Planning session" && $0.state == .on },
                  "Dragging a renamed terminal into a split and back preserves its name and session")
        workspace.nextTab()
        try await wait { self.visible(WKWebView.self).first === shell }
        workspace.splitRight()
        try await wait { self.visible(WKWebView.self).count == 2 }
        workspace.splitBelow()
        try await wait { self.visible(WKWebView.self).count == 3 }
        workspace.window.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(nanoseconds: 500_000_000)
        let sizes = visible(WKWebView.self).map { NSStringFromSize($0.frame.size) }.joined(separator: ", ")
        try check(visible(NSSplitView.self).count >= 1 && visible(WKWebView.self).allSatisfy { $0.frame.width > 30 && $0.frame.height > 30 },
                  "Nested right and bottom splits have visible terminals (" + sizes + ")")
        try check(visible(NSTextField.self).filter { $0.stringValue == "Active" }.count == 1,
                  "Only the focused split pane displays the Active indicator")
        guard let selectedTab = visible(TerminalDragButton.self).first(where: { $0.title.hasPrefix("Shell 2") }),
              let rename = selectedTab.menu?.items.first, let action = rename.action else {
            throw WorkspaceError("Missing shell tab rename action")
        }
        try check(selectedTab.state == .on && selectedTab.layer?.borderWidth == 2,
                  "The selected terminal tab has an accent outline")
        _ = NSApp.sendAction(action, to: rename.target, from: rename)
        guard let sheet = workspace.window.attachedSheet,
              let field = children(NSTextField.self, in: sheet.contentView!).first(where: {
                  $0.accessibilityLabel() == "Tab name"
              }) else { throw WorkspaceError("Missing terminal rename sheet") }
        field.stringValue = "Development shell"
        workspace.window.endSheet(sheet, returnCode: .alertFirstButtonReturn)
        try await wait { self.visible(TerminalDragButton.self).contains {
            $0.title == "Development shell · 3" && $0.state == .on
        } }
        try check(visible(WKWebView.self).contains { $0 === shell },
                  "Renaming a selected split tab preserves the running terminal")
        guard let split = visible(NSSplitView.self).first(where: { $0.isVertical }),
              let development = visible(TerminalDragButton.self).first(where: { $0.title.hasPrefix("Development shell") }),
              let planning = visible(TerminalDragButton.self).first(where: { $0.title == "Planning session" })
        else { throw WorkspaceError("Missing split or reorderable tabs") }
        split.setPosition(split.bounds.width * 0.37, ofDividerAt: 0)
        workspace.window.contentView?.layoutSubtreeIfNeeded()
        let shellWidth = shell.frame.width
        try drag(development, to: planning.convert(NSPoint(x: 3, y: planning.bounds.midY), to: nil))
        workspace.window.contentView?.layoutSubtreeIfNeeded()
        try check(visible(NSSplitView.self).contains { $0 === split } && abs(shell.frame.width - shellWidth) < 1,
                  "Reordering a terminal tab preserves its resized split")
        guard let movedDevelopment = visible(TerminalDragButton.self).first(where: { $0.title.hasPrefix("Development shell") }),
              let trailingPlanning = visible(TerminalDragButton.self).first(where: { $0.title == "Planning session" })
        else { throw WorkspaceError("Tabs missing after reorder") }
        try check(movedDevelopment.convert(.zero, to: nil).x < trailingPlanning.convert(.zero, to: nil).x,
                  "Dropping a tab before its neighbor changes the tab order")
        try drag(movedDevelopment, to: trailingPlanning.convert(
            NSPoint(x: trailingPlanning.bounds.maxX - 3, y: trailingPlanning.bounds.midY), to: nil))
        workspace.open(other)
        try await wait { self.visible(WKWebView.self).count == 1 }
        guard let projects = visible(NSTableView.self).first(where: {
            $0.accessibilityLabel() == "Projects and worktrees"
        }) else { throw WorkspaceError("Missing project sidebar") }
        try check(projects.numberOfRows == 2 && projects.selectedRow == 1, "Sidebar lists both worktrees and selects the active one")
        func labelX(_ row: Int) -> CGFloat? {
            guard let cell = projects.view(atColumn: 0, row: row, makeIfNecessary: true) else { return nil }
            cell.layoutSubtreeIfNeeded()
            func find(_ view: NSView) -> NSTextField? { view as? NSTextField ?? view.subviews.lazy.compactMap(find).first }
            return find(cell).map { $0.convert(NSPoint.zero, to: cell).x }
        }
        try check((labelX(1) ?? 0) > (labelX(0) ?? 0) + 8, "A worktree is indented under its project in the sidebar")
        projects.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        try await wait { self.visible(WKWebView.self).count == 3 }
        workspace.previousTab()
        try await wait { self.visible(WKWebView.self).first === first }
        try check(await screen(first).contains("Reply=first-is-live"), "Worktree switch restores tabs, splits and live scrollback")
        workspace.toggleProjects()
        workspace.window.contentView?.layoutSubtreeIfNeeded()
        try check(projects.isHiddenOrHasHiddenAncestor && first.frame.width > workspaceWidth + 180,
                  "Hiding Projects expands the terminal without replacing its session")
        workspace.toggleProjects()
        try check(!projects.isHiddenOrHasHiddenAncestor && projects.selectedRow == 0,
                  "Showing Projects restores sidebar selection")
        let hiddenRoot = try GitRepository(folder: other).root
        guard let hiddenDeck = workspace.states[hiddenRoot.path]?.deck, workspace.current?.repo.root != hiddenRoot else {
            throw WorkspaceError("The other worktree is not open in the background")
        }
        let flood = hiddenDeck.runCommand("seq 1 400000; echo flood-done", title: "Flood")
        for _ in 0..<250 where hiddenDeck.commandRecords(id: flood.id).first?.status != "exited" {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        try check(hiddenDeck.commandRecords(id: flood.id).first?.status == "exited",
                  "A terminal in a worktree you are not looking at keeps running through megabytes of output")
        workspace.window.orderOut(nil)
        let closedFlood = hiddenDeck.runCommand("seq 1 400000; echo flood-done", title: "Closed flood")
        for _ in 0..<250 where hiddenDeck.commandRecords(id: closedFlood.id).first?.status != "exited" {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        let closedStatus = hiddenDeck.commandRecords(id: closedFlood.id).first?.status
        workspace.present(restore: false)
        try check(closedStatus == "exited", "Terminals keep running through megabytes of output while the window is closed")
        try check(projects.menu?.items.first?.title == "New Workspace…", "The project context menu offers New Workspace")
        var createdWorkspace: URL?
        var createdDone = false
        workspace.createWorkspace(named: "Review Copy", from: root) { createdWorkspace = $0; createdDone = true }
        try await wait { createdDone }
        guard let createdWorkspace else { throw WorkspaceError("New Workspace did not create a worktree") }
        try check(createdWorkspace.lastPathComponent == "review-copy" && (try GitRepository(folder: createdWorkspace)).branch() == "review-copy"
                  && workspace.window.title.hasPrefix("review-copy"),
                  "New Workspace creates a worktree and branch named after the task and opens it")
        try await wait { self.visible(WKWebView.self).count == 1 && self.visible(WKWebView.self).first !== first }
        try check(projects.numberOfRows == 3, "The new workspace joins the Projects sidebar with its own Claude tab")
        guard let removeNew = projects.menu?.items.first(where: { $0.title == "Remove from Projects" }) else { throw WorkspaceError("No remove") }
        func confirmRemoval() {
            if let sheet = workspace.window.attachedSheet { workspace.window.endSheet(sheet, returnCode: .alertSecondButtonReturn) }
        }
        projects.selectRowIndexes(IndexSet(integer: projects.selectedRow), byExtendingSelection: false)
        _ = NSApp.sendAction(removeNew.action!, to: removeNew.target, from: removeNew)
        try check(workspace.window.attachedSheet != nil, "Removing a worktree with a running Claude Code tab asks first")
        confirmRemoval()
        try check(workspace.states[createdWorkspace.path] == nil, "Removing a worktree closes its terminals")
        _ = try GitRepository.call(root, ["worktree", "remove", "--force", createdWorkspace.path])
        workspace.open(root)
        try waitForRestoredProject()
        guard let remove = projects.menu?.items.first(where: { $0.title == "Remove from Projects" }),
              let removeAction = remove.action else { throw WorkspaceError("Missing project removal action") }
        workspace.open(other)
        _ = NSApp.sendAction(removeAction, to: remove.target, from: remove); confirmRemoval()
        try check(projects.numberOfRows == 1 && projects.selectedRow == 0 && FileManager.default.fileExists(atPath: other.path)
                  && workspace.current?.repo.root == (try GitRepository(folder: root)).root,
                  "Removing the active project selects the next project and keeps the Git folder")
        try waitForRestoredProject()

        func waitForRestoredProject() throws {
            try check(visible(WKWebView.self).first === first,
                      "Reopening a removed project restores its original terminal")
        }
        guard let toolbar = workspace.window.toolbar,
              let leadingControls = toolbar.items.first?.view,
              let tabs = children(NSSegmentedControl.self, in: leadingControls).first,
              let selectTab = tabs.action else { throw WorkspaceError("Missing leading toolbar tabs") }
        try check(tabs.selectedSegment == 0 && tabs.label(forSegment: 0) == "CLI",
                  "CLI is selected in the leading toolbar")
        tabs.selectedSegment = 2
        _ = NSApp.sendAction(selectTab, to: tabs.target, from: tabs)
        try check(tabs.selectedSegment == 2 && visible(WKWebView.self).isEmpty, "Files tab is selected and hides the terminal workspace")
        try await wait { self.visible(NSOutlineView.self).first?.numberOfRows ?? 0 > 0 }
        guard let browser = visible(NSOutlineView.self).first?.enclosingScrollView else {
            throw WorkspaceError("Missing Files browser")
        }
        try check(browser.frame.width > 150 && browser.frame.width < workspaceWidth / 2,
                  "File browser occupies a sidebar")
        let search = visible(NSSearchField.self)[0]; search.stringValue = ".env"
        search.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: search))
        let outline = visible(NSOutlineView.self)[0]
        try await wait { (outline.item(atRow: 0) as? FileNode)?.path == "services/web/.config/.env.local" }
        outline.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        if let action = outline.action { _ = NSApp.sendAction(action, to: outline.target, from: outline) }
        try await wait { self.visible(FileTextView.self).first?.string.contains("TITLE=") == true }
        let editor = visible(FileTextView.self)[0]
        editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
        editor.insertText("PORT=4000\n", replacementRange: editor.selectedRange())
        workspace.saveFile()
        try check(try String(contentsOf: envFile, encoding: .utf8).contains("PORT=4000"), "Files search opens ignored nested config and Save writes original file")
        try check(visible(NSOutlineView.self).first === outline && search.stringValue == ".env" && outline.selectedRow == 0,
                  "Opening a file keeps the sidebar, search, and selection visible")
        search.stringValue = ""
        search.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: search))
        guard let indexRow = (0..<outline.numberOfRows).first(where: {
            (outline.item(atRow: $0) as? FileNode)?.path == "index.html"
        }), let action = outline.action else { throw WorkspaceError("Missing second file in sidebar") }
        outline.selectRowIndexes(IndexSet(integer: indexRow), byExtendingSelection: false)
        _ = NSApp.sendAction(action, to: outline.target, from: outline)
        try await wait { self.visible(FileTextView.self).first?.string == "Ready\n" }
        let code = visible(FileTextView.self)[0]; code.selectAll(nil)
        code.insertText("Hello from Studio\n", replacementRange: code.selectedRange())
        workspace.saveFile(); workspace.toggleDiff()
        try await wait { self.visible(NSTextView.self).contains { $0.string.contains("+Hello from Studio") } }
        try check(visible(WKWebView.self).isEmpty && visible(FileTextView.self).isEmpty,
                  "Working Changes replaces Files and the terminal workspace")
        try check(tabs.selectedSegment == 1, "The Diff shortcut updates the selected toolbar tab")
        tabs.selectedSegment = 0
        _ = NSApp.sendAction(selectTab, to: tabs.target, from: tabs)
        try check(visible(WKWebView.self).first === first, "The CLI tab restores the same terminal")
        try await send("after-inspector\r", to: first)
        try await wait { await self.screen(first).contains("Reply=after-inspector") }
        workspace.nextTab()
        try await send("python3 ../serve.py\r", to: shell)
        let portFile = folder.appendingPathComponent("port")
        try await wait { fm.fileExists(atPath: portFile.path) }
        let port = try String(contentsOf: portFile, encoding: .utf8)
        let (html, response) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/index.html")!)
        try check((response as? HTTPURLResponse)?.statusCode == 200 && html == Data("Hello from Studio\n".utf8),
                  "Shell dev server serves the edited page over loopback")
        let repo = try GitRepository(folder: root)
        guard let command = workspace.runTerminalCommand("printf 'MCP_VISIBLE\\n'; exit 7", title: "MCP fixture", in: repo) else {
            throw WorkspaceError("MCP command did not create a terminal")
        }
        try await wait {
            self.workspace.commandRecords(at: repo.root, id: command.id, tailLines: 1).first?.exitCode == 7
        }
        let record = workspace.commandRecords(at: repo.root, id: command.id, tailLines: 1).first
        try check(record?.output == "MCP_VISIBLE" && record?.status == "exited",
                  "MCP command reports the output and exit status of its PTY")
        guard let commandView = visible(WKWebView.self).first else { throw WorkspaceError("Missing command tab") }
        try await wait { await self.screen(commandView).contains("MCP_VISIBLE") }
        try check(visible(TerminalDragButton.self).contains { $0.title == "MCP fixture" && $0.state == .on },
                  "MCP command output appears in the selected tab")
        let reviewRepo = try GitRepository(folder: other)
        workspace.open(reviewRepo); workspace.open(repo)
        let titleBefore = workspace.window.title
        guard let background = workspace.runTerminalCommand("printf 'IN_REVIEW\\n'", title: "Background", in: reviewRepo) else {
            throw WorkspaceError("MCP command did not open in the other worktree")
        }
        try await wait { self.workspace.commandRecords(at: reviewRepo.root, id: background.id, tailLines: 1).first?.status == "exited" }
        try check(workspace.current?.repo.root == repo.root && workspace.window.title == titleBefore
                  && workspace.commandRecords(at: reviewRepo.root, id: background.id, tailLines: 1).first?.output == "IN_REVIEW",
                  "A command Claude Code runs in another worktree opens there without switching the window")
        guard let reviewState = workspace.states[reviewRepo.root.path], let reviewDeck = reviewState.deck else {
            throw WorkspaceError("The other worktree has no terminals")
        }
        try await wait { reviewDeck.sendToClaude("ready\n") }
        for _ in 0..<16 { reviewDeck.sendToClaude("busy\n"); try await Task.sleep(nanoseconds: 300_000_000) }
        try check(reviewState.activity.working, "Claude Code writing output in another worktree shows as working")
        try await wait { reviewState.activity.attention }
        let reviewRow = (0..<projects.numberOfRows).first {
            (projects.view(atColumn: 0, row: $0, makeIfNecessary: true)?.toolTip ?? "").hasPrefix(reviewRepo.root.path + "\n")
        }
        let marked = reviewRow.flatMap { projects.view(atColumn: 0, row: $0, makeIfNecessary: true)?.toolTip }?
            .hasSuffix("Claude Code is done or needs you") == true
        try check(marked && NSApp.dockTile.badgeLabel == "1",
                  "When Claude Code stops in another worktree, its sidebar row and the Dock badge ask for attention")
        workspace.open(reviewRepo)
        try check(!reviewState.activity.attention && NSApp.dockTile.badgeLabel == nil, "Opening the worktree clears its attention mark")
        workspace.open(repo)
        let reviewPath = reviewRepo.root.path
        workspace.openInNewWindow(reviewPath)
        guard let detached = workspace.separateWindows[reviewPath] else { throw WorkspaceError("No separate window") }
        try check(detached.states[reviewPath]?.deck === reviewDeck && workspace.states[reviewPath] == nil
                  && detached.window.isVisible && detached.window.title.hasPrefix("Review") && reviewDeck.openClaudeTabs > 0
                  && workspace.current?.repo.root == repo.root,
                  "Open in New Window moves the worktree with its running terminals into a window of its own")
        let detachedRow = (0..<projects.numberOfRows).first {
            projects.view(atColumn: 0, row: $0, makeIfNecessary: true)?.toolTip == reviewPath + "\nOpen in its own window"
        }
        workspace.open(reviewRepo)
        try check(detachedRow != nil && workspace.current?.repo.root == repo.root && workspace.separateWindows[reviewPath] === detached,
                  "Projects marks the worktree, and choosing it brings its window forward instead of opening it twice")
        guard let inWindow = workspace.runTerminalCommand("printf 'IN_WINDOW\\n'", title: "In window", in: reviewRepo) else {
            throw WorkspaceError("MCP command did not reach the separate window")
        }
        try await wait { detached.commandRecords(at: reviewRepo.root, id: inWindow.id, tailLines: 1).first?.output == "IN_WINDOW" }
        try check(true, "A Claude Code command for that worktree opens in its window")
        detached.window.performClose(nil)
        try check(workspace.separateWindows.isEmpty && workspace.states[reviewPath]?.deck === reviewDeck && reviewDeck.openClaudeTabs > 0
                  && !detached.window.isVisible && workspace.current?.repo.root == repo.root,
                  "Closing the window gives the worktree back to the main window with its terminals still running")
        workspace.previousTab()
        workspace.previousTab()
        try await send("finish\r", to: first)
        try await wait { self.visible(NSButton.self).contains { $0.title == "Restart Claude" } }
        try check(await screen(first).contains("SESSION_FINISHED"), "Exited CLI keeps scrollback and shows Restart Claude")
        try check(visible(NSButton.self).allSatisfy { $0.accessibilityLabel() != "Close terminal" },
                  "Pane footers have no close button")
        guard let testTab = visible(TerminalDragButton.self).first(where: { $0.title == "MCP fixture" }),
              let closeTab = testTab.menu?.items.first(where: { $0.title == "Close Tab" }),
              let closeAction = closeTab.action else { throw WorkspaceError("Missing tab close action") }
        _ = NSApp.sendAction(closeAction, to: closeTab.target, from: closeTab)
        try check(!visible(TerminalDragButton.self).contains { $0.title == "MCP fixture" } &&
                  visible(WKWebView.self).first === first,
                  "Closing an inactive tab from its context menu preserves the selected tab")
        guard let splitTab = visible(TerminalDragButton.self).first(where: { $0.title.hasPrefix("Development shell") }),
              let closeSplit = splitTab.menu?.items.first(where: { $0.title == "Close Tab" }),
              let closeSplitAction = closeSplit.action else { throw WorkspaceError("Missing split tab close action") }
        _ = NSApp.sendAction(closeSplitAction, to: closeSplit.target, from: closeSplit)
        guard let confirmation = workspace.window.attachedSheet else { throw WorkspaceError("Missing confirmation for running sessions") }
        workspace.window.endSheet(confirmation, returnCode: .alertSecondButtonReturn)
        try await wait { !self.visible(TerminalDragButton.self).contains { $0.title.hasPrefix("Development shell") } }
        try check(visible(WKWebView.self).first === first, "Closing a split tab leaves the other terminal tab open")

        let history = ClaudeHistory.folder(for: repoRoot)
        try fm.createDirectory(at: history, withIntermediateDirectories: true)
        try Data(#"{"type":"ai-title","aiTitle":"Saved chat"}"#.utf8).write(to: history.appendingPathComponent(session + ".jsonl"))
        try check(ClaudeHistory.chats(for: repoRoot).map(\.title) == ["Saved chat"], "Chat history lists the tab's conversation")
        guard let savedName = try savedTabs().first(where: { $0.session == session })?.name else {
            throw WorkspaceError("The Claude tab is no longer saved")
        }
        workspace.shutdown(); workspace.window.orderOut(nil)
        let reopened = Workspace(); workspace = reopened
        reopened.present(restore: false); reopened.open(root)
        try await wait {
            guard let web = self.visible(WKWebView.self).first else { return false }
            return await self.screen(web).contains("Args [--chrome --resume \(session)]")
        }
        try check(true, "Reopening the app resumes the saved Claude tab with --resume")
        try check(visible(TerminalDragButton.self).contains { $0.title == savedName }, "The resumed tab keeps its name")

        workspace.showUpdate("Update", detail: "2 new commits on main")
        try check(workspace.updateTitle == "Update", "An available update shows the Update button in the toolbar")
        workspace.showUpdate(nil)
        try check(workspace.updateTitle == nil, "The Update button hides when there is nothing to update")

        // Sites and worktree environments, against a fake yerd that records its calls.
        let calls = folder.appendingPathComponent("yerd-calls.log")
        let reviewRoot = try GitRepository(folder: other).root
        let fakeYerd = folder.appendingPathComponent("yerd")
        let yerdScript = """
        #!/bin/sh
        echo "$*" >> '\(calls.path)'
        case "$*" in
          "status --json") echo '{"type":"status","report":{"daemon_pid":1,"tld":"test"}}' ;;
          "sites --json") echo '{"sites":[{"name":"demo-review","document_root":"\(reviewRoot.path)","php":"8.4","secure":true,"kind":"linked"},{"name":"elsewhere","document_root":"/tmp/elsewhere","php":"8.4","secure":false,"kind":"linked"}]}' ;;
          "domain list --json") echo '{"domains":[{"name":"demo-review","primary":"demo-review.test","domains":["demo-review.test","*.demo-review.test"]}]}' ;;
          "proxy list --json") echo '{"type":"proxies","proxies":[],"rules":[]}' ;;
          *) echo '{"type":"ok"}' ;;
        esac
        """
        try Data(yerdScript.utf8).write(to: fakeYerd); chmod(fakeYerd.path, 0o755)
        UserDefaults.standard.set(fakeYerd.path, forKey: "yerdExecutable")
        try Data("APP_DOMAIN=demo.test\nSECRET=keep\n".utf8).write(to: root.appendingPathComponent(".env"))
        func put(_ path: String, _ text: String) throws {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
        try put(".yerd.toml", "name = \"demo\"\nphp = \"8.4\"\nsecure = true\ndomains = [\"*.demo\"]\n")
        try put("web/.yerd.toml", "name = \"demo-web\"\nsecure = true\n\n[proxy_rules]\n\"/\" = \"http://127.0.0.1:3900\"\n")
        try put("web/package.json", #"{"scripts":{"dev":"echo WEB_PORT=$PORT; exec python3 -m http.server $PORT --bind 127.0.0.1"}}"#)
        try put("crashy/.yerd.toml", "name = \"demo-crashy\"\n\n[proxy_rules]\n\"/\" = \"http://127.0.0.1:3901\"\n")
        try put("crashy/package.json", #"{"scripts":{"dev":"echo CRASH_RUN; exit 3"}}"#)
        try put("only-on-main/.yerd.toml", "name = \"demo-main-only\"\n\n[proxy_rules]\n\"/\" = \"http://127.0.0.1:3902\"\n")
        try put("only-on-main/package.json", #"{"scripts":{"dev":"true"}}"#)
        // The worktree has the apps' files, as if they were committed; only-on-main exists on the main checkout only.
        for path in ["web/package.json", "crashy/package.json"] {
            let target = reviewRoot.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: root.appendingPathComponent(path), to: target)
        }
        func yerdCalls() -> String { (try? String(contentsOf: calls, encoding: .utf8)) ?? "" }
        func sitesTable() -> NSTableView? { visible(NSTableView.self).first { $0.accessibilityLabel() == "Yerd sites" } }
        func environment() throws -> EnvironmentRecord? {
            let records = try JSONDecoder().decode([Preferences].self, from: UserDefaults.standard.data(forKey: "worktrees") ?? Data("[]".utf8))
            return records.first { $0.path == reviewRoot.path }?.environment
        }
        workspace.open(other)
        workspace.toggleSites()
        try await wait { (sitesTable()?.numberOfRows ?? 0) == 2 }
        try check(true, "The Sites view lists Yerd sites")
        guard let setUp = visible(NSButton.self).first(where: { $0.title == "Set Up Environment" }), setUp.isEnabled else {
            throw WorkspaceError("Set Up Environment is missing or disabled")
        }
        setUp.performClick(nil)
        try await wait { yerdCalls().contains("link demo-review \(reviewRoot.path)") && (try? environment()) != nil }
        let reviewEnv = try String(contentsOf: reviewRoot.appendingPathComponent(".env"), encoding: .utf8)
        try check(EnvFile.value(of: "APP_DOMAIN", in: reviewEnv) == "demo-review.test" && EnvFile.value(of: "SECRET", in: reviewEnv) == "keep",
                  "Set Up Environment copies .env from the main checkout and gives the worktree its own domain")
        try check(yerdCalls().contains("use demo-review 8.4") && yerdCalls().contains("secure demo-review")
                  && yerdCalls().contains("domain add demo-review *.demo-review.test"),
                  "Set Up Environment links a copy of the main checkout's Yerd site with PHP, HTTPS and its wildcard")
        try check(try environment()?.sites == ["demo-review"], "The environment is saved for teardown")
        workspace.toggleSites()

        // Processes (phase 2) and the environment tools behind MCP (phase 3).
        func status() -> EnvironmentStatus? { workspace.environmentStatus(at: reviewRoot) }
        func process(_ name: String) -> EnvironmentStatus.Process? { status()?.processes.first { $0.name == name } }
        guard let webPort = try environment()?.ports["demo-web"] else { throw WorkspaceError("The web process got no port") }
        try check(yerdCalls().contains("proxy add demo-web-review http://127.0.0.1:\(webPort)")
                  && (try environment()?.proxies) == ["demo-crashy-review", "demo-web-review"],
                  "Each proxied app gets a free port and a Yerd proxy on the worktree's domain; one the worktree lacks is skipped")
        try await wait { process("demo-web")?.state == "running" && process("demo-web")?.healthy == true }
        try check(process("demo-web")?.url == "https://demo-web-review.test" && process("demo-web")?.port == webPort
                  && visible(TerminalDragButton.self).contains { $0.title == "▶ demo-web" },
                  "A process runs in its own named tab with its port, and its health check passes")
        try check(try workspace.processLog(at: reviewRoot, name: "demo-web", lines: 50).contains("WEB_PORT=\(webPort)"),
                  "The process sees its port in PORT")
        try await wait {
            ((try? workspace.processLog(at: reviewRoot, name: "demo-crashy", lines: 100))?.components(separatedBy: "CRASH_RUN").count ?? 0) >= 5
        }
        try check(["restarting", "running"].contains(process("demo-crashy")?.state ?? ""), "A crashing process is restarted with a delay")
        try workspace.restartProcess(at: reviewRoot, name: "demo-web")
        try check(process("demo-web")?.state == "restarting", "restart_process restarts a process")
        try await wait { process("demo-web")?.state == "running" && process("demo-web")?.healthy == true }
        try check(try workspace.processLog(at: reviewRoot, name: "demo-web", lines: 200).components(separatedBy: "WEB_PORT=").count >= 3,
                  "read_process_log returns the output across restarts")
        var unknown = false
        do { _ = try workspace.processLog(at: reviewRoot, name: "missing", lines: 10) } catch { unknown = true }
        try check(unknown && status()?.domain == "demo-review.test" && status()?.sites == ["demo-review"],
                  "environment_status reports the domain and sites, and unknown processes are refused")
        guard let supervisor = workspace.states[reviewRoot.path]?.supervisor else { throw WorkspaceError("No process supervisor") }
        supervisor.isIdle = { true }
        supervisor.tick()
        try check(process("demo-web")?.state == "idle", "An idle worktree's processes stop")
        supervisor.isIdle = { false }
        workspace.open(other)
        try await wait { process("demo-web")?.state == "running" }
        try check(true, "Opening the worktree again starts its idle processes")
        supervisor.isIdle = { true }; supervisor.tick(); supervisor.isIdle = { false }
        try check(process("demo-web")?.state == "idle", "The processes stop again for the next check")
        workspace.touch(reviewRoot)
        try await wait { process("demo-web")?.state == "running" }
        try check(true, "A Claude Code tool call in a worktree starts its idle processes again")
        workspace.processAction("demo-web", "send")
        try await wait {
            for web in self.visible(WKWebView.self) where await self.screen(web).contains("Reply=Recent output of the demo-web process:") { return true }
            return false
        }
        try check(true, "Send Log to Claude pastes the process output into the Claude tab")
        workspace.toggleSites()
        try await wait { self.visible(NSButton.self).contains { $0.title == "Remove Environment" } }
        visible(NSButton.self).first { $0.title == "Remove Environment" }?.performClick(nil)
        guard let removal = workspace.window.attachedSheet else { throw WorkspaceError("Missing removal confirmation") }
        workspace.window.endSheet(removal, returnCode: .alertSecondButtonReturn)
        try await wait { yerdCalls().contains("unlink demo-review") && (try? environment()) == nil }
        try check(yerdCalls().contains("proxy remove demo-web-review") && workspace.states[reviewRoot.path]?.supervisor == nil,
                  "Remove Environment unlinks the site and proxy, stops the processes and forgets the environment")
        workspace.setUpEnvironment()
        try await wait { (try? environment()) != nil && process("demo-web")?.state == "running" }
        try Data().write(to: calls)
        guard let liveProjects = visible(NSTableView.self).first(where: { $0.accessibilityLabel() == "Projects and worktrees" }),
              let removeReview = liveProjects.menu?.items.first(where: { $0.title == "Remove from Projects" }) else {
            throw WorkspaceError("No remove")
        }
        _ = NSApp.sendAction(removeReview.action!, to: removeReview.target, from: removeReview)
        guard let removeSheet = workspace.window.attachedSheet else {
            throw WorkspaceError("Missing project removal confirmation")
        }
        workspace.window.endSheet(removeSheet, returnCode: .alertSecondButtonReturn)
        try await wait { yerdCalls().contains("unlink demo-review") && yerdCalls().contains("proxy remove demo-web-review") }
        let afterRemoval = try JSONDecoder().decode([Preferences].self, from: UserDefaults.standard.data(forKey: "worktrees") ?? Data())
        try check(workspace.states[reviewRoot.path]?.supervisor == nil && !afterRemoval.contains { $0.path == reviewRoot.path }
                  && FileManager.default.fileExists(atPath: reviewRoot.path),
                  "Removing a worktree from Projects stops its processes and unlinks its Yerd sites and proxies, and keeps its folder")
        guard let lastRemove = liveProjects.menu?.items.first(where: { $0.title == "Remove from Projects" }),
              let lastAction = lastRemove.action else { throw WorkspaceError("Missing project removal action") }
        for _ in 0..<5 where liveProjects.numberOfRows > 0 {
            liveProjects.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
            _ = NSApp.sendAction(lastAction, to: lastRemove.target, from: lastRemove); confirmRemoval()
        }
        try check(liveProjects.numberOfRows == 0 && visible(WKWebView.self).isEmpty && workspace.current == nil,
                  "Removing the last project returns to the welcome view")
        workspace.shutdown(); workspace.window.orderOut(nil)
        var records = try JSONDecoder().decode([Preferences].self, from: UserDefaults.standard.data(forKey: "worktrees") ?? Data())
        var orphan = Preferences(path: folder.appendingPathComponent("deleted-worktree").path)
        orphan.environment = EnvironmentRecord(worktree: orphan.path, slug: "gone", domain: "demo-gone", sites: ["demo-gone"])
        records.append(orphan)
        UserDefaults.standard.set(try JSONEncoder().encode(records), forKey: "worktrees")
        let relaunched = Workspace(); workspace = relaunched
        try await wait { yerdCalls().contains("unlink demo-gone") }
        try check(true, "At launch, sites of a worktree that no longer exists are unlinked")

    }
}
