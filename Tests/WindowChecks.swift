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
        let fixture = "#!/bin/sh\nif [ -z \"${NO_COLOR+x}\" ]; then printf '\\033[38;2;218;119;86mFixture active [%s]\\033[0m\\n' \"$1\"; else echo \"Fixture active [$1]\"; fi\nwhile IFS= read -r cmd; do\ncase \"$cmd\" in\nfinish) echo SESSION_FINISHED; exit 0;;\n*) echo \"Reply=$cmd\";;\nesac\ndone\n"
        try Data(fixture.utf8).write(to: cli); chmod(cli.path, 0o755)
        UserDefaults.standard.set(cli.path, forKey: "claudeExecutable")
        UserDefaults.standard.removeObject(forKey: "worktrees")
        UserDefaults.standard.removeObject(forKey: "activeWorktree")
        UserDefaults.standard.removeObject(forKey: "projectsHidden")
        setenv("NO_COLOR", "1", 1)
        workspace = Workspace(); workspace.present(restore: false); workspace.open(root)
        try await wait { guard let web = self.visible(WKWebView.self).first else { return false }; return await self.screen(web).contains("Fixture active [--chrome]") }
        let first = visible(WKWebView.self)[0]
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
        let shellEdge = shell.convert(NSPoint(x: 8, y: shell.bounds.midY), to: nil)
        try drag(claudeTab, to: shellEdge)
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
        try check(true, "Dragging a pane back to the bar creates a tab and preserves the running process")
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
        workspace.open(other)
        try await wait { self.visible(WKWebView.self).count == 1 }
        guard let projects = visible(NSTableView.self).first(where: {
            $0.accessibilityLabel() == "Projects and worktrees"
        }) else { throw WorkspaceError("Missing project sidebar") }
        try check(projects.numberOfRows == 2 && projects.selectedRow == 1, "Sidebar lists both worktrees and selects the active one")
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
        var requested: URL?
        workspace.openInNewWindow = { requested = $0 }
        guard let openInWindow = projects.menu?.items.first, let action = openInWindow.action else {
            throw WorkspaceError("Missing project window action")
        }
        _ = NSApp.sendAction(action, to: openInWindow.target, from: openInWindow)
        try check(requested?.path == root.resolvingSymlinksInPath().path, "Project context menu opens the chosen worktree in a new window")
        workspace.openInNewWindow = nil
        let detached = Workspace(separate: true)
        detached.present(restore: false)
        detached.open(other)
        try await wait { children(WKWebView.self, in: detached.window.contentView!).count == 1 }
        try check(children(NSTableView.self, in: detached.window.contentView!).allSatisfy {
            $0.accessibilityLabel() != "Projects and worktrees"
        }, "Separate project window has no Projects sidebar")
        detached.window.performClose(nil)
        try check(workspace.window.isVisible && visible(WKWebView.self).first === first,
                  "Closing a separate window leaves the original workspace running")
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
        workspace.previousTab()
        try await send("finish\r", to: first)
        try await wait { self.visible(NSButton.self).contains { $0.title == "Restart Claude" } }
        try check(await screen(first).contains("SESSION_FINISHED"), "Exited CLI keeps scrollback and shows Restart Claude")
    }
}
