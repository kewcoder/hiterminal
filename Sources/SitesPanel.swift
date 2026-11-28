import AppKit

/// The Sites view: every Yerd site with its URL and status, and the current worktree's environment.
final class SitesPanel: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    struct Model {
        var snapshot: YerdSnapshot?
        var error: String?
        var hasYerd = true
        var hasConfig = false
        var isMainCheckout = false
        var offersDatabase = false
        var record: EnvironmentRecord?
        /// Folders whose sites belong to the current project, most specific first.
        var worktreeRoot: String?
        var projectRoot: String?
        var health: [String: Bool] = [:]
        var processes: [ProcessRow] = []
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
    var setUp: ((DatabaseMode) -> Void)?
    var remove: (() -> Void)?
    var processAction: ((String, String) -> Void)?
    private(set) var model = Model()
    private let title = label("Sites", size: 15, weight: .semibold)
    private let yerdState = label("", size: 12, color: .secondaryLabelColor)
    private let environmentState = label("", size: 12, color: .secondaryLabelColor)
    private let table = NSTableView()
    private let processTable = NSTableView()
    private var setUpButton: NSButton!, removeButton: NSButton!, openButton: NSButton!
    private let databaseMode = NSPopUpButton()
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
        databaseMode.addItems(withTitles: ["Shared database", "Own database"])
        databaseMode.controlSize = .small
        databaseMode.setAccessibilityLabel("Database for this worktree")
        let header = padded(stack([title, yerdState, spacer(), reload], gap: 8), x: 14, y: 10)
        let environment = padded(vertical([
            label("This worktree", size: 13, weight: .semibold),
            environmentState,
            stack([setUpButton, databaseMode, openButton, removeButton, spacer()], gap: 6)
        ]), x: 14, y: 8)
        environmentState.maximumNumberOfLines = 3
        environmentState.lineBreakMode = .byWordWrapping
        configure(table, columns: [("site", "Site", 150), ("url", "URL", 230), ("serves", "Serves", 170), ("status", "Status", 90)])
        table.doubleAction = #selector(openRow); table.target = self
        let menu = NSMenu()
        menu.addItem(withTitle: "Open in Browser", action: #selector(openRow), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Copy URL", action: #selector(copyRow), keyEquivalent: "").target = self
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
        pin(vertical([header, rule(), environment, rule(), processes, rule(), scroll]), in: content)
        content.wantsLayer = true
        content.layer?.backgroundColor = NSColor.textBackgroundColor.cgColor
        update(Model())
    }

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
        rows = (model.snapshot?.sites ?? []).sorted { (rank($0), $0.site.name) < (rank($1), $1.site.name) }
        table.reloadData()
        processTable.reloadData()
        processHeading.isHidden = model.processes.isEmpty
        processScroll.isHidden = model.processes.isEmpty
        if model.isMainCheckout {
            environmentState.stringValue = "This is the main checkout. Open a linked worktree to give it its own domain."
        } else if !model.hasConfig {
            environmentState.stringValue = "Add hiterminal.toml to the main checkout to give worktrees their own environment."
        } else if let record = model.record {
            let db = record.database.map { "own database \($0)" } ?? "shared database"
            environmentState.stringValue = "https://\(record.domain).\(model.snapshot?.tld ?? "test") · sites \(record.sites.joined(separator: ", ")) · \(db)"
        } else {
            environmentState.stringValue = "No environment yet. Set it up to give this worktree its own domain and .env."
        }
        let canSetUp = model.hasYerd && model.hasConfig && !model.isMainCheckout
        setUpButton.isEnabled = canSetUp
        setUpButton.title = model.record == nil ? "Set Up Environment" : "Set Up Again"
        databaseMode.isHidden = !canSetUp || !model.offersDatabase
        if let database = model.record?.database, !database.isEmpty { databaseMode.selectItem(at: 1) }
        removeButton.isHidden = model.record == nil
        openButton.isHidden = model.record == nil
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
                if let upstream = info.upstream {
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
    @objc private func reloadClicked() { refresh?() }
    @objc private func setUpClicked() { setUp?(databaseMode.indexOfSelectedItem == 1 && !databaseMode.isHidden ? .own : .shared) }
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
