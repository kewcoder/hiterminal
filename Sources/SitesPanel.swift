import AppKit

/// The Sites view: every Yerd site with its URL and status, and the current worktree's environment.
final class SitesPanel: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuItemValidation {
    struct Model {
        var snapshot: YerdSnapshot?
        var error: String?
        var hasYerd = true
        var hasConfig = false
        var isMainCheckout = false
        var record: EnvironmentRecord?
        /// Folders whose sites belong to the current project, most specific first.
        var worktreeRoot: String?
        var projectRoot: String?
        var health: [String: Bool] = [:]
        var processes: [ProcessRow] = []
        /// Linked sites whose folder no longer exists.
        var missing: Set<String> = []
    }

    /// The Cloudflare tunnel section.
    struct TunnelModel {
        var installed = false
        var version: String?
        var loggedIn = false
        var loading = true
        var error: String?
        var tunnels: [(id: String, title: String)] = []
        var selected: String?
        var domain = ""
        var hasCredentials = false
        var dnsReady: Bool?
        var running = false
        var connections = 0
        var lastError: String?
        var hasSites = false
        var connected = false
        var apex = false
        /// Another connected worktree is already at the apex.
        var apexTaken = false
        var urls: [String] = []
    }

    struct ProcessRow: Equatable {
        var name: String
        var state: String
        var port: Int?
        var url: String?
        var healthy: Bool?
    }

    let content = NSView()
    var refresh: (() -> Void)?
    var setUp: (() -> Void)?
    var remove: (() -> Void)?
    var processAction: ((String, String) -> Void)?
    /// Unlinks Yerd sites or removes whole-host proxies, after asking.
    var removeSites: (([YerdSiteInfo]) -> Void)?
    private var cleanUpButton: NSButton!
    var tunnelAction: ((String) -> Void)?
    private(set) var tunnelModel = TunnelModel()
    private let tunnelState = label("", size: 12, color: .secondaryLabelColor)
    private let tunnelShare = label("", size: 12, color: .secondaryLabelColor, mono: true)
    private let tunnelPopup = NSPopUpButton()
    private let domainField = NSTextField()
    private var installButton: NSButton!, loginButton: NSButton!, startButton: NSButton!, logButton: NSButton!
    private var connectButton: NSButton!, openTunnelButton: NSButton!, copyTunnelButton: NSButton!, apexButton: NSButton!
    private var tunnelControls: NSView!, shareControls: NSView!
    private(set) var model = Model()
    private let title = label("Sites", size: 15, weight: .semibold)
    private let yerdState = label("", size: 12, color: .secondaryLabelColor)
    private let environmentState = label("", size: 12, color: .secondaryLabelColor)
    private let table = NSTableView()
    private let processTable = NSTableView()
    private var setUpButton: NSButton!, removeButton: NSButton!, openButton: NSButton!
    private var rows: [YerdSiteInfo] = []
    private let processHeading = label("Processes", size: 13, weight: .semibold)
    private var processScroll: NSScrollView!

    override init() {
        super.init()
        let reload = button("", "arrow.clockwise", target: self, action: #selector(reloadClicked))
        reload.toolTip = "Refresh"; reload.setAccessibilityLabel("Refresh sites")
        setUpButton = button("Set Up Environment", "wand.and.stars", target: self, action: #selector(setUpClicked))
        removeButton = button("Remove Environment", "trash", target: self, action: #selector(removeClicked))
        openButton = button("Open", "safari", target: self, action: #selector(openEnvironment))
        cleanUpButton = button("Remove Missing", "trash.slash", target: self, action: #selector(removeMissing))
        cleanUpButton.toolTip = "Unlink the Yerd sites whose folders no longer exist"
        let header = padded(stack([title, yerdState, spacer(), cleanUpButton, reload], gap: 8), x: 14, y: 10)
        let environment = padded(vertical([
            label("This worktree", size: 13, weight: .semibold),
            environmentState,
            stack([setUpButton, openButton, removeButton, spacer()], gap: 6)
        ]), x: 14, y: 8)
        environmentState.maximumNumberOfLines = 3
        environmentState.lineBreakMode = .byWordWrapping
        configure(table, columns: [("site", "Site", 150), ("url", "URL", 230), ("serves", "Serves", 170), ("status", "Status", 90)])
        table.doubleAction = #selector(openRow); table.target = self
        let menu = NSMenu()
        menu.addItem(withTitle: "Open in Browser", action: #selector(openRow), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Copy URL", action: #selector(copyRow), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Remove Site…", action: #selector(removeRow), keyEquivalent: "").target = self
        table.menu = menu
        table.setAccessibilityLabel("Yerd sites")
        configure(processTable, columns: [("name", "Process", 150), ("state", "State", 120), ("port", "Port", 70), ("url", "URL", 230)])
        processTable.setAccessibilityLabel("Worktree processes")
        let processMenu = NSMenu()
        for (title, action) in [("Start", "start"), ("Stop", "stop"), ("Restart", "restart"), ("Show Log", "log"), ("Send Log to Claude", "send")] {
            let item = processMenu.addItem(withTitle: title, action: #selector(processMenuItem(_:)), keyEquivalent: "")
            item.target = self; item.representedObject = action
        }
        processTable.menu = processMenu
        processTable.doubleAction = #selector(showProcessLog); processTable.target = self
        let scroll = NSScrollView(); scroll.documentView = table; scroll.hasVerticalScroller = true; scroll.drawsBackground = false
        processScroll = NSScrollView(); processScroll.documentView = processTable; processScroll.hasVerticalScroller = true
        processScroll.drawsBackground = false
        processScroll.heightAnchor.constraint(equalToConstant: 132).isActive = true
        let processes = padded(vertical([processHeading, processScroll]), x: 14, y: 6)
        pin(vertical([header, rule(), environment, rule(), makeTunnelSection(), rule(), processes, rule(), scroll]), in: content)
        content.wantsLayer = true
        content.layer?.backgroundColor = NSColor.textBackgroundColor.cgColor
        update(Model())
    }

    private func makeTunnelSection() -> NSView {
        installButton = button("Install", "arrow.down.circle", target: self, action: #selector(tunnelButton(_:)))
        installButton.identifier = .init("install")
        loginButton = button("Log In", "person.crop.circle", target: self, action: #selector(tunnelButton(_:)))
        loginButton.identifier = .init("login")
        startButton = button("Start", "play.fill", target: self, action: #selector(tunnelButton(_:)))
        logButton = button("Log", "text.alignleft", target: self, action: #selector(tunnelButton(_:)))
        logButton.identifier = .init("log")
        connectButton = button("Connect", "link", target: self, action: #selector(tunnelButton(_:)))
        openTunnelButton = button("Open", "safari", target: self, action: #selector(tunnelButton(_:)))
        openTunnelButton.identifier = .init("open")
        copyTunnelButton = button("", "doc.on.doc", target: self, action: #selector(tunnelButton(_:)))
        copyTunnelButton.identifier = .init("copy"); copyTunnelButton.toolTip = "Copy public URLs"
        apexButton = NSButton(checkboxWithTitle: "At the domain itself", target: self, action: #selector(apexChanged))
        apexButton.toolTip = "Serve this worktree's first site at the tunnel domain: api.example.com instead of api--site.example.com. For apps that build hosts from a base domain."
        let reload = button("", "arrow.clockwise", target: self, action: #selector(tunnelButton(_:)))
        reload.identifier = .init("refresh"); reload.toolTip = "Read tunnels from Cloudflare"
        tunnelPopup.target = self; tunnelPopup.action = #selector(chooseTunnel)
        tunnelPopup.setAccessibilityLabel("Cloudflare tunnel")
        tunnelPopup.widthAnchor.constraint(lessThanOrEqualToConstant: 260).isActive = true
        domainField.placeholderString = "example.com"
        domainField.toolTip = "The Cloudflare domain this tunnel serves. Worktree sites get one name each under it."
        domainField.target = self; domainField.action = #selector(domainChanged)
        domainField.cell?.sendsActionOnEndEditing = true
        domainField.widthAnchor.constraint(equalToConstant: 170).isActive = true
        domainField.setAccessibilityLabel("Tunnel domain")
        for text in [tunnelState, tunnelShare] {
            text.maximumNumberOfLines = 0; text.lineBreakMode = .byWordWrapping; text.isSelectable = true
            text.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        }
        tunnelControls = stack([tunnelPopup, domainField, startButton, logButton, spacer()], gap: 6)
        shareControls = stack([connectButton, openTunnelButton, copyTunnelButton, apexButton, spacer()], gap: 6)
        return padded(vertical([
            stack([label("Cloudflare Tunnel", size: 13, weight: .semibold), spacer(), installButton, loginButton, reload], gap: 6),
            tunnelControls, tunnelState, shareControls, tunnelShare
        ]), x: 14, y: 8)
    }

    func updateTunnel(_ model: TunnelModel) {
        tunnelModel = model
        installButton.isHidden = model.installed || model.loading
        loginButton.isHidden = !model.installed || model.loggedIn || model.loading
        let ready = model.installed && model.loggedIn
        tunnelControls.isHidden = !ready
        shareControls.isHidden = !ready || model.tunnels.isEmpty
        tunnelShare.isHidden = shareControls.isHidden

        tunnelPopup.removeAllItems()
        for tunnel in model.tunnels {
            tunnelPopup.addItem(withTitle: tunnel.title)
            tunnelPopup.lastItem?.representedObject = tunnel.id
        }
        if !model.tunnels.isEmpty { tunnelPopup.menu?.addItem(.separator()) }
        tunnelPopup.addItem(withTitle: "New Tunnel…"); tunnelPopup.lastItem?.representedObject = "create"
        if let index = model.tunnels.firstIndex(where: { $0.id == model.selected }) { tunnelPopup.selectItem(at: index) }
        tunnelPopup.isEnabled = !model.running
        if domainField.currentEditor() == nil { domainField.stringValue = model.domain }
        domainField.isEnabled = !model.running

        startButton.title = model.running ? "Stop" : "Start"
        startButton.image = NSImage(systemSymbolName: model.running ? "stop.fill" : "play.fill", accessibilityDescription: nil)
        startButton.identifier = .init(model.running ? "stop" : "start")
        startButton.isEnabled = model.running || (model.selected != nil && model.hasCredentials && model.domain.contains("."))

        var lines: [String] = []
        if model.loading && !model.installed {
            lines.append("Looking for cloudflared…")
        } else if !model.installed {
            lines.append("cloudflared is not installed. Install runs brew install cloudflared in a terminal.")
        } else if !model.loggedIn {
            lines.append("cloudflared \(model.version ?? "") · Log in to Cloudflare to list your tunnels, then refresh.")
        } else if let error = model.error {
            lines.append(error)
        } else if model.tunnels.isEmpty {
            lines.append(model.loading ? "Reading tunnels…" : "No tunnels on this account yet. Choose New Tunnel… to create one.")
        } else {
            if model.running {
                lines.append(model.connections > 0
                             ? "Running · \(model.connections) connection\(model.connections == 1 ? "" : "s") to Cloudflare"
                             : "Starting…")
            } else {
                lines.append("Stopped" + (model.lastError.map { " · " + $0 } ?? ""))
            }
            if !model.hasCredentials {
                lines.append("This tunnel's credentials are not in ~/.cloudflared, so it can only run on the computer that created it.")
            }
            if model.dnsReady == false, let id = model.selected, !model.domain.isEmpty {
                lines.append("*.\(model.domain) does not resolve yet. In Cloudflare DNS, add a proxied CNAME record: *  →  \(id).cfargotunnel.com")
            }
        }
        tunnelState.stringValue = lines.joined(separator: "\n")

        connectButton.title = model.connected ? "Disconnect" : "Connect"
        connectButton.image = NSImage(systemSymbolName: model.connected ? "xmark.circle" : "link", accessibilityDescription: nil)
        connectButton.identifier = .init(model.connected ? "disconnect" : "connect")
        connectButton.isEnabled = model.connected || (model.hasSites && model.selected != nil)
        openTunnelButton.isHidden = !model.connected || !model.running
        copyTunnelButton.isHidden = !model.connected || model.urls.isEmpty
        apexButton.title = model.domain.isEmpty ? "At the domain itself" : "At \(model.domain)"
        apexButton.state = model.apex ? .on : .off
        apexButton.isEnabled = model.hasSites && (model.apex || !model.apexTaken)
        if !model.hasSites {
            tunnelShare.stringValue = "This worktree has no Yerd sites to share. Set up its environment first."
        } else if model.connected {
            tunnelShare.stringValue = (model.running ? "" : "Shared when the tunnel runs:\n") + model.urls.joined(separator: "\n")
        } else {
            tunnelShare.stringValue = "Connect to share this worktree's sites:\n" + model.urls.joined(separator: "\n")
        }
    }

    @objc private func tunnelButton(_ sender: NSButton) {
        if let action = sender.identifier?.rawValue { tunnelAction?(action) }
    }

    @objc private func chooseTunnel() {
        guard let value = tunnelPopup.selectedItem?.representedObject as? String else { return }
        tunnelAction?(value == "create" ? "create" : "select:" + value)
    }

    @objc private func apexChanged() { tunnelAction?(apexButton.state == .on ? "apex:on" : "apex:off") }

    @objc private func domainChanged() { tunnelAction?("domain:" + domainField.stringValue) }

    private func configure(_ table: NSTableView, columns: [(String, String, CGFloat)]) {
        for (id, name, width) in columns {
            let column = NSTableColumn(identifier: .init(id)); column.title = name; column.width = width
            table.addTableColumn(column)
        }
        table.usesAlternatingRowBackgroundColors = true
        table.rowHeight = 24
        table.dataSource = self; table.delegate = self
    }

    func update(_ model: Model) {
        self.model = model
        if !model.hasYerd {
            yerdState.stringValue = "Yerd is not installed. Install it from yerd.app, then run sudo yerd elevate."
        } else if let error = model.error {
            yerdState.stringValue = error
        } else if let snapshot = model.snapshot {
            yerdState.stringValue = snapshot.running ? "Yerd running · .\(snapshot.tld)" : "Yerd daemon is not running"
        } else {
            yerdState.stringValue = "Reading Yerd…"
        }
        let worktree = model.worktreeRoot, project = model.projectRoot
        func rank(_ info: YerdSiteInfo) -> Int {
            if let record = model.record, record.sites.contains(info.site.name) || record.proxies.contains(info.site.name) { return 0 }
            if let worktree, info.site.documentRoot.hasPrefix(worktree) { return 1 }
            if let project, info.site.documentRoot.hasPrefix(project) { return 2 }
            return 3
        }
        rows = Self.rows(model.snapshot).sorted { (rank($0), $0.site.name) < (rank($1), $1.site.name) }
        let missing = rows.filter { model.missing.contains($0.site.name) }.count
        cleanUpButton.isHidden = missing == 0
        cleanUpButton.title = "Remove \(missing) Missing"

        table.reloadData()
        processTable.reloadData()
        processHeading.isHidden = model.processes.isEmpty
        processScroll.isHidden = model.processes.isEmpty
        if model.isMainCheckout {
            environmentState.stringValue = "This is the main checkout. Open a linked worktree to give it its own domain."
        } else if !model.hasConfig {
            environmentState.stringValue = "The main checkout has no .yerd.toml, so there is nothing to copy for this worktree."
        } else if let record = model.record {
            let names = (record.sites + record.proxies).joined(separator: ", ")
            environmentState.stringValue = "https://\(record.domain).\(model.snapshot?.tld ?? "test") · \(names) · shared database"
        } else {
            environmentState.stringValue = "No environment yet. Set it up to serve this worktree on its own domain, from the main checkout's .yerd.toml files."
        }
        let canSetUp = model.hasYerd && model.hasConfig && !model.isMainCheckout
        setUpButton.isEnabled = canSetUp
        setUpButton.title = model.record == nil ? "Set Up Environment" : "Set Up Again"
        removeButton.isHidden = model.record == nil
        openButton.isHidden = model.record == nil
    }

    /// Every Yerd site, then every whole-host proxy, which Yerd lists apart.
    static func rows(_ snapshot: YerdSnapshot?) -> [YerdSiteInfo] {
        guard let snapshot else { return [] }
        let proxies = snapshot.proxies.map { proxy -> YerdSiteInfo in
            let domains = proxy.domains ?? [proxy.name + "." + snapshot.tld]
            return YerdSiteInfo(site: YerdSite(name: proxy.name, documentRoot: "", php: nil, secure: proxy.secure ?? false, kind: "proxy"),
                                primary: domains.first { !$0.hasPrefix("*.") } ?? proxy.name + "." + snapshot.tld,
                                domains: domains, upstream: proxy.target)
        }
        return snapshot.sites + proxies
    }

    func updateProcesses(_ rows: [ProcessRow]) {
        model.processes = rows
        processTable.reloadData()
        processHeading.isHidden = rows.isEmpty
        processScroll.isHidden = rows.isEmpty
    }

    func numberOfRows(in tableView: NSTableView) -> Int { tableView === processTable ? model.processes.count : rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let id = tableColumn?.identifier.rawValue ?? ""
        let text: String, color: NSColor
        if tableView === processTable {
            let process = model.processes[row]
            switch id {
            case "name": text = process.name; color = .labelColor
            case "state":
                let health = process.healthy.map { $0 ? " · healthy" : " · unhealthy" } ?? ""
                text = process.state + health
                color = process.state == "running" && process.healthy != false ? .systemGreen
                    : process.state == "stopped" ? .secondaryLabelColor : .systemOrange
            case "port": text = process.port.map(String.init) ?? "–"; color = .secondaryLabelColor
            default: text = process.url ?? ""; color = .linkColor
            }
        } else {
            let info = rows[row]
            switch id {
            case "site": text = info.site.name; color = .labelColor
            case "url":
                let wildcard = info.domains.contains { $0.hasPrefix("*.") } ? "  + *." : ""
                text = info.primary + wildcard; color = .linkColor
            case "serves":
                text = info.upstream.map { "→ " + $0.replacingOccurrences(of: "http://", with: "") }
                    ?? (info.site.php.map { "PHP " + $0 } ?? "static"); color = .secondaryLabelColor
            default:
                if model.missing.contains(info.site.name) {
                    text = "folder missing"; color = .systemRed
                } else if let upstream = info.upstream {
                    let up = model.health[upstream]
                    text = up == nil ? "checking" : up! ? "up" : "down"
                    color = up == nil ? .secondaryLabelColor : up! ? .systemGreen : .systemRed
                } else {
                    text = info.site.secure ? "https" : "http"; color = .secondaryLabelColor
                }
            }
        }
        let cell = label(text, size: 12, color: color, mono: id == "url" || id == "port")
        cell.lineBreakMode = .byTruncatingTail
        cell.toolTip = text
        return padded(cell, x: 4, y: 3)
    }

    private var clickedSite: YerdSiteInfo? {
        let row = table.clickedRow >= 0 ? table.clickedRow : table.selectedRow
        return rows.indices.contains(row) ? rows[row] : nil
    }
    @objc private func openRow() { if let url = clickedSite.flatMap({ URL(string: $0.url) }) { NSWorkspace.shared.open(url) } }
    @objc private func copyRow() {
        guard let site = clickedSite else { return }
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(site.url, forType: .string)
    }
    @objc private func openEnvironment() {
        guard let record = model.record, let url = URL(string: "https://\(record.domain).\(model.snapshot?.tld ?? "test")") else { return }
        NSWorkspace.shared.open(url)
    }
    @objc private func removeRow() {
        guard let site = clickedSite, Self.removable(site) else { return }
        removeSites?([site])
    }
    @objc private func removeMissing() { removeSites?(rows.filter { model.missing.contains($0.site.name) }) }
    static func removable(_ info: YerdSiteInfo) -> Bool { info.site.kind == "linked" || info.site.kind == "proxy" }
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard item.action == #selector(removeRow) else { return true }
        return clickedSite.map(Self.removable) ?? false
    }
    @objc private func reloadClicked() { refresh?() }
    @objc private func setUpClicked() { setUp?() }
    @objc private func removeClicked() { remove?() }
    private var clickedProcess: ProcessRow? {
        let row = processTable.clickedRow >= 0 ? processTable.clickedRow : processTable.selectedRow
        return model.processes.indices.contains(row) ? model.processes[row] : nil
    }
    @objc private func processMenuItem(_ sender: NSMenuItem) {
        guard let process = clickedProcess, let action = sender.representedObject as? String else { return }
        processAction?(process.name, action)
    }
    @objc private func showProcessLog() { if let process = clickedProcess { processAction?(process.name, "log") } }
}
