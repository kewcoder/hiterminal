import AppKit

/// The Cloudflare tunnel in the Sites view: one tunnel for the app, shared by the worktrees you connect to it.
extension Workspace {
    var tunnel: TunnelController { TunnelController.shared }
    private var everyState: [Worktree] { home.allWindows.flatMap { Array($0.states.values) } }

    /// Called once by the main window: follows the tunnel's changes and starts it again if it ran at the last quit.
    func setUpTunnel() {
        tunnel.onChange = { [weak self] in
            self?.allWindows.forEach { $0.updateTunnelPanel() }
        }
        tunnel.refresh()
        guard tunnel.wantsRunning, saved.contains(where: { $0.tunnel == true }) else { return }
        // The worktrees' sites come from Yerd, which the first refresh reads.
        refreshTunnelSites { [weak self] in
            guard let self, self.tunnel.wantsRunning, !self.tunnel.running else { return }
            self.waitForTunnelList { self.tunnel.start { error in if let error { NSLog("Hiterminal tunnel: %@", error.localizedDescription) } } }
        }
    }

    private func waitForTunnelList(_ then: @escaping () -> Void, attempts: Int = 40) {
        if !tunnel.status.loading { return then() }
        guard attempts > 0 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in self?.waitForTunnelList(then, attempts: attempts - 1) }
    }

    // MARK: Sites the tunnel shares

    static func tunnelSites(root: String, record: EnvironmentRecord?, snapshot: YerdSnapshot, apex: Bool = false) -> [TunnelSite] {
        let sites = snapshot.sites.filter { info in
            record?.sites.contains(info.site.name) == true || info.site.documentRoot == root
                || info.site.documentRoot.hasPrefix(root + "/")
        }.enumerated().map { TunnelSite(domains: $1.domains, secure: $1.site.secure, apex: apex && $0 == 0) }
        let proxies = snapshot.proxies.filter { record?.proxies.contains($0.name) == true }.map {
            TunnelSite(domains: $0.domains ?? [$0.name + "." + snapshot.tld], secure: $0.secure ?? false)
        }
        return sites + proxies
    }

    /// Works out every open worktree's sites from a Yerd snapshot and gives the connected ones to the tunnel.
    func applyTunnelSites(_ snapshot: YerdSnapshot) {
        tunnel.snapshot = snapshot
        tunnel.tld = snapshot.tld
        syncTunnelSites()
    }

    /// Gives the tunnel the sites of every connected worktree in Projects, opened since launch or not.
    func syncTunnelSites() {
        guard let snapshot = tunnel.snapshot else { return }
        for state in everyState {
            state.tunnelSites = Self.tunnelSites(root: state.repo.root.path, record: state.prefs.environment, snapshot: snapshot,
                                                 apex: state.prefs.tunnelApex == true)
        }
        var entries = Dictionary(home.saved.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        for state in everyState { entries[state.repo.root.path] = state.prefs }
        tunnel.update(sites: entries.values.filter { $0.tunnel == true }.sorted { $0.path < $1.path }.flatMap {
            Self.tunnelSites(root: $0.path, record: $0.environment, snapshot: snapshot, apex: $0.tunnelApex == true)
        })
    }

    func refreshTunnelSites(then: (() -> Void)? = nil) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let snapshot = try? YerdClient()?.snapshot()
            DispatchQueue.main.async {
                if let snapshot { self?.applyTunnelSites(snapshot) }
                then?()
            }
        }
    }

    // MARK: Panel

    func updateTunnelPanel() {
        let status = tunnel.status
        var model = SitesPanel.TunnelModel()
        model.installed = status.installed; model.version = status.version; model.loggedIn = status.loggedIn
        model.loading = status.loading; model.error = status.error
        model.tunnels = status.tunnels.map { tunnel in
            var title = tunnel.name
            if tunnel.connectors > 0 { title += " · \(tunnel.connectors) running" }
            if Cloudflared.credentials(for: tunnel.id) == nil { title += " · not on this Mac" }
            return (tunnel.id, title)
        }
        model.selected = tunnel.runningID ?? tunnel.selectedID
        if let id = model.selected {
            model.domain = tunnel.domain(for: id)
            model.hasCredentials = Cloudflared.credentials(for: id) != nil
            if !model.domain.isEmpty { tunnel.checkDNS(model.domain) }
            model.dnsReady = tunnel.dnsReady[model.domain]
        }
        model.running = tunnel.running; model.connections = tunnel.connections; model.lastError = tunnel.lastError
        if let state = current {
            model.hasSites = !state.tunnelSites.isEmpty
            model.connected = state.prefs.tunnel == true
            model.apex = state.prefs.tunnelApex == true
            // Only one worktree can be at the apex: the first connected one, by path.
            model.apexTaken = !model.apex && everyState.contains { $0 !== state && $0.prefs.tunnel == true && $0.prefs.tunnelApex == true }
            var map = tunnel.map
            if map.domain.isEmpty { map.domain = model.domain }
            // Before it connects, show the worktree's addresses as they will be.
            if !model.connected { map.sites = state.tunnelSites + map.sites }
            model.urls = map.publicURLs(for: state.tunnelSites)
        }
        sites.updateTunnel(model)
    }

    // MARK: Actions

    func tunnelAction(_ action: String) {
        switch action {
        case "refresh": tunnel.refresh(); refreshSites()
        case "install": runSetupCommand("brew install cloudflared", title: "Install cloudflared")
        case "login": runSetupCommand("cloudflared tunnel login", title: "Cloudflare login")
        case "create": askForTunnelName()
        case "start": startTunnel()
        case "stop": tunnel.stop()
        case "log": showTunnelLog()
        case "connect": setTunnelConnection(true)
        case "disconnect": setTunnelConnection(false)
        case "apex:on": setTunnelApex(true)
        case "apex:off": setTunnelApex(false)
        case "open":
            if let url = tunnelURLs().first.flatMap(URL.init(string:)) { NSWorkspace.shared.open(url) }
        case "copy":
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(tunnelURLs(includingWildcards: true).joined(separator: "\n"), forType: .string)
        default:
            if action.hasPrefix("select:") {
                tunnel.selectedID = String(action.dropFirst(7))
                if tunnel.running && tunnel.runningID != tunnel.selectedID { restartTunnel() } else { updateTunnelPanel() }
            } else if action.hasPrefix("domain:"), let id = tunnel.selectedID {
                let domain = String(action.dropFirst(7))
                guard domain != tunnel.domain(for: id) else { return }
                tunnel.setDomain(domain, for: id)
                tunnel.update(sites: tunnel.sites)
                if tunnel.running { restartTunnel() } else { updateTunnelPanel() }
            }
        }
    }

    private func tunnelURLs(includingWildcards: Bool = false) -> [String] {
        guard let state = current else { return [] }
        return tunnel.map.publicURLs(for: state.tunnelSites).filter { includingWildcards || !$0.contains("*") }
    }

    private func runSetupCommand(_ command: String, title: String) {
        guard let deck = current?.deck else {
            let alert = NSAlert(); alert.messageText = "Open a worktree first"
            alert.informativeText = "Hiterminal runs `\(command)` in one of its terminals."
            alert.beginSheetModal(for: window); return
        }
        _ = deck.runCommand(command, title: title)
        showPanel(.terminal)
    }

    private func askForTunnelName() {
        let alert = NSAlert(); alert.messageText = "New Cloudflare tunnel"
        alert.informativeText = "cloudflared creates the tunnel on your account and keeps its credentials in ~/.cloudflared."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.placeholderString = "hiterminal"; field.stringValue = "hiterminal"
        alert.accessoryView = field; alert.window.initialFirstResponder = field
        alert.addButton(withTitle: "Create"); alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] result in
            let name = field.stringValue.trimmingCharacters(in: .whitespaces)
            guard let self, result == .alertFirstButtonReturn, !name.isEmpty else { self?.updateTunnelPanel(); return }
            self.tunnel.create(name) { error in if let error { self.tunnelFailed(error) } }
        }
    }

    private func startTunnel() {
        guard let selected = tunnel.selected else { return }
        guard selected.connectors > 0 else { return tunnel.start { [weak self] error in if let error { self?.tunnelFailed(error) } } }
        let alert = NSAlert()
        alert.messageText = "\(selected.name) is already running somewhere else"
        alert.informativeText = "Cloudflare splits requests between every place a tunnel runs, so some requests would go to the other one, which does not have Hiterminal's rules. Stop it there first, or run it here anyway."
        alert.addButton(withTitle: "Cancel"); alert.addButton(withTitle: "Run Here Too")
        alert.beginSheetModal(for: window) { [weak self] result in
            guard result == .alertSecondButtonReturn else { return }
            self?.tunnel.start { error in if let error { self?.tunnelFailed(error) } }
        }
    }

    private func restartTunnel() {
        tunnel.restart { [weak self] error in if let error { self?.tunnelFailed(error) } }
        updateTunnelPanel()
    }

    private func setTunnelConnection(_ on: Bool) {
        guard let state = current else { return }
        state.prefs.tunnel = on ? true : nil
        persist()
        syncTunnelSites()
        if on && !tunnel.running && tunnel.selected != nil { startTunnel() }
        updateTunnelPanel()
    }

    /// Serves the worktree's first site at the tunnel domain itself. The tunnel restarts, since the domain gets a rule of its own.
    private func setTunnelApex(_ on: Bool) {
        guard let state = current else { return }
        state.prefs.tunnelApex = on ? true : nil
        persist()
        syncTunnelSites()
        if tunnel.running { restartTunnel() } else { updateTunnelPanel() }
    }

    private func tunnelFailed(_ error: Error) {
        let alert = NSAlert(); alert.messageText = "The tunnel did not start"
        alert.informativeText = error.localizedDescription
        alert.beginSheetModal(for: window)
        updateTunnelPanel()
    }

    private func showTunnelLog() {
        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 420), styleMask: [.titled, .resizable],
                             backing: .buffered, defer: false)
        sheet.title = "cloudflared log"; sheet.isRestorable = false
        let text = NSTextView(), scroll = textScroll(text)
        text.string = tunnel.log.isEmpty ? "The tunnel has not run since Hiterminal started." : tunnel.log.joined(separator: "\n")
        text.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        let done = button("Done", target: sheet, action: #selector(NSWindow.performClose(_:)))
        done.keyEquivalent = "\r"
        done.target = self; done.action = #selector(closeTunnelLog(_:))
        pin(vertical([scroll, rule(), padded(stack([spacer(), done]), y: 6)]), in: sheet.contentView!)
        window.beginSheet(sheet)
        text.scrollToEndOfDocument(nil)
    }

    @objc func closeTunnelLog(_ sender: NSButton) {
        if let sheet = sender.window { sheet.sheetParent?.endSheet(sheet) }
    }
}
