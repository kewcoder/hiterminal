import AppKit

private final class Pane: NSObject {
    let grip = TerminalDragButton()
    var onClose: (() -> Void)?
    /// Called when the session's status changes, so the tab list can show it.
    var changed: (() -> Void)?
    var customTabName: String?
    let session: TerminalSession
    let view = NSView()
    private let state = label("", size: 11, color: .secondaryLabelColor)
    private let activeBadge = label("Active", size: 11, weight: .semibold, color: .controlAccentColor)
    private var restart: NSButton!, choose: NSButton!
    init(root: URL, kind: TerminalKind, command: String? = nil, claudeSession: String? = nil) {
        session = TerminalSession(root: root, kind: kind, command: command, claudeSession: claudeSession)
        super.init()
        restart = button("Restart", "arrow.clockwise", target: self, action: #selector(retry))
        choose = button("Choose executable…", target: self, action: #selector(chooseCLI))
        grip.title = ""; grip.isBordered = false
        grip.image = NSImage(systemSymbolName: "circle.grid.2x3.fill", accessibilityDescription: "Move terminal")
        grip.toolTip = "Drag this pane to a terminal edge or back to the tab bar. Right-click for pane actions."
        let paneMenu = NSMenu()
        let close = NSMenuItem(title: "Close Pane", action: #selector(closePane), keyEquivalent: "")
        close.target = self
        paneMenu.addItem(close)
        grip.menu = paneMenu
        activeBadge.isHidden = true
        let footer = padded(stack([grip, activeBadge, state, spacer(), choose, restart], gap: 4), x: 9, y: 3)
        footer.heightAnchor.constraint(equalToConstant: 31).isActive = true
        pin(vertical([session.view, rule(), footer]), in: view)
        session.onStatus = { [weak self] in self?.update() }
        update()
    }
    private func update() {
        state.stringValue = session.status; state.toolTip = session.status
        choose.isHidden = session.kind != .claude || (!session.needsExecutable && !session.exited)
        restart.isHidden = !session.exited && !session.needsExecutable
        restart.title = session.needsExecutable ? "Retry" : session.kind == .claude ? "Restart Claude" : "Restart Shell"
        changed?()
    }
    func highlight(_ selected: Bool) {
        activeBadge.isHidden = !selected
        state.textColor = selected ? .labelColor : .secondaryLabelColor
    }
    @objc private func closePane() { onClose?() }
    @objc private func retry() { session.start(); session.focus() }
    @objc private func chooseCLI() {
        guard let window = view.window else { return }
        let panel = NSOpenPanel(); panel.canChooseDirectories = false; panel.showsHiddenFiles = true
        panel.prompt = "Choose executable"
        panel.beginSheetModal(for: window) { [weak self] reply in
            guard let self, reply == .OK, let url = panel.url else { return }
            guard FileManager.default.isExecutableFile(atPath: url.path) else {
                self.state.stringValue = "The selected file is not executable."; return
            }
            UserDefaults.standard.set(url.path, forKey: "claudeExecutable"); self.retry()
        }
    }
}

private final class TerminalSplitView: NSSplitView {
    override var isFlipped: Bool { true }
    private var initialLayout = true
    override func resizeSubviews(withOldSize oldSize: NSSize) {
        guard arrangedSubviews.count == 2 else { super.resizeSubviews(withOldSize: oldSize); return }
        let first = arrangedSubviews[0], second = arrangedSubviews[1]
        let length = isVertical ? bounds.width : bounds.height
        guard length > dividerThickness else { return }
        let oldLength = (isVertical ? oldSize.width : oldSize.height) - dividerThickness
        let oldFirst = isVertical ? first.frame.width : first.frame.height
        let ratio = initialLayout || oldLength <= 0 ? 0.5 : min(0.95, max(0.05, oldFirst / oldLength))
        initialLayout = false
        let left = floor((length - dividerThickness) * ratio)
        let right = length - dividerThickness - left
        if isVertical {
            first.frame = NSRect(x: 0, y: 0, width: left, height: bounds.height)
            second.frame = NSRect(x: left + dividerThickness, y: 0, width: right, height: bounds.height)
        } else {
            first.frame = NSRect(x: 0, y: 0, width: bounds.width, height: left)
            second.frame = NSRect(x: 0, y: left + dividerThickness, width: bounds.width, height: right)
        }
    }
}

private indirect enum PaneLayout {
    case leaf(Pane)
    case split(vertical: Bool, PaneLayout, PaneLayout)

    var panes: [Pane] {
        switch self {
        case .leaf(let pane): return [pane]
        case .split(_, let first, let second): return first.panes + second.panes
        }
    }
    func replacing(_ target: Pane, with replacement: PaneLayout?) -> PaneLayout? {
        switch self {
        case .leaf(let pane): return pane === target ? replacement : self
        case .split(let vertical, let first, let second):
            let left = first.replacing(target, with: replacement), right = second.replacing(target, with: replacement)
            if let left, let right { return .split(vertical: vertical, left, right) }
            return left ?? right
        }
    }
    func render(in bounds: NSRect) -> NSView {
        switch self {
        case .leaf(let pane):
            pane.view.removeFromSuperview(); pane.view.translatesAutoresizingMaskIntoConstraints = true
            pane.view.frame = bounds; return pane.view
        case .split(let vertical, let first, let second):
            let split = TerminalSplitView(frame: bounds); split.isVertical = vertical; split.dividerStyle = .thin
            var half = NSRect(origin: .zero, size: bounds.size)
            if vertical { half.size.width /= 2 } else { half.size.height /= 2 }
            split.addArrangedSubview(first.render(in: half)); split.addArrangedSubview(second.render(in: half))
            split.adjustSubviews()
            return split
        }
    }
}
/// Where terminal tabs are listed: in a row above the terminals, or in a list on their right. One setting for every window.
enum TerminalTabPlacement: String {
    case top, right
    static let changed = Notification.Name("HiterminalTerminalTabPlacement")
    static var current: TerminalTabPlacement {
        get { TerminalTabPlacement(rawValue: UserDefaults.standard.string(forKey: "terminalTabPlacement") ?? "") ?? .top }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: "terminalTabPlacement")
            NotificationCenter.default.post(name: changed, object: nil)
        }
    }
    static func toggle() { current = current == .top ? .right : .top }

    static let widths: ClosedRange<CGFloat> = 160...420
    static let defaultWidth: CGFloat = 220
    static var width: CGFloat {
        get {
            let saved = CGFloat(UserDefaults.standard.double(forKey: "terminalTabListWidth"))
            return saved > 0 ? min(widths.upperBound, max(widths.lowerBound, saved)) : defaultWidth
        }
        set {
            UserDefaults.standard.set(Double(newValue), forKey: "terminalTabListWidth")
            NotificationCenter.default.post(name: changed, object: nil)
        }
    }
}

private final class TabListView: NSView { override var isFlipped: Bool { true } }

private final class TerminalTab {
    let id = UUID(), holder = NSView()
    var name: String
    var layout: PaneLayout, active: Pane
    init(name: String, pane: Pane) { self.name = name; layout = .leaf(pane); active = pane }
    func render() {
        holder.subviews.forEach { $0.removeFromSuperview() }
        let bounds = holder.bounds.isEmpty ? NSRect(x: 0, y: 0, width: 700, height: 450) : holder.bounds
        pin(layout.render(in: bounds), in: holder)
    }
}

final class TerminalDeck: NSObject {
    let content = NSView()
    private let root: URL
    private let page = NSView()
    private var tabs: [TerminalTab] = [], selected: TerminalTab?
    private var serial = 0
    private let tabStrip = NSStackView()
    private let tabScroll = NSScrollView()
    /// The list of tabs on the right of the terminals, shown instead of the row when the placement is `.right`.
    private let side = NSView(), sideStack = NSStackView(), sideScroll = NSScrollView()
    private let sideHandle = ResizeHandle()
    private var sideWidth: NSLayoutConstraint!, pageToEdge: NSLayoutConstraint!, pageToSide: NSLayoutConstraint!
    private var placementButton: NSButton!, listSpacer: NSView!, tabCount: NSTextField!
    private var placement = TerminalTabPlacement.current
    private var refreshQueued = false
    private var empty: NSView!
    private enum Source { case tab(TerminalTab), pane(Pane), new(TerminalKind) }
    private enum Destination { case bar(Int), edge(TerminalTab, Pane, DockEdge) }
    private let preview = NSView()
    private var actionRow: NSView!
    private var historyButton: NSButton!
    /// Called when the set of Claude tabs, their order or their names change, so the workspace can save them.
    var onChange: (() -> Void)?
    init(root: URL, startWithClaude: Bool = true, restore: [SavedClaudeTab] = []) {
        self.root = root
        super.init()
        content.wantsLayer = true; content.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        tabStrip.orientation = .horizontal; tabStrip.spacing = 4; tabStrip.alignment = .centerY
        let rail = NSView(); tabStrip.translatesAutoresizingMaskIntoConstraints = false; rail.addSubview(tabStrip)
        NSLayoutConstraint.activate([tabStrip.leadingAnchor.constraint(equalTo: rail.leadingAnchor),
            tabStrip.trailingAnchor.constraint(equalTo: rail.trailingAnchor), tabStrip.centerYAnchor.constraint(equalTo: rail.centerYAnchor)])
        rail.translatesAutoresizingMaskIntoConstraints = false; tabScroll.documentView = rail
        tabScroll.drawsBackground = false; tabScroll.hasHorizontalScroller = false
        rail.heightAnchor.constraint(equalTo: tabScroll.contentView.heightAnchor).isActive = true
        tabScroll.heightAnchor.constraint(equalToConstant: 30).isActive = true
        func launcher(_ kind: TerminalKind, _ icon: String, _ action: Selector) -> NSButton {
            let control = TerminalDragButton(title: "", target: self, action: action)
            control.image = NSImage(systemSymbolName: icon, accessibilityDescription: kind.rawValue)
            control.toolTip = "Click for a new " + kind.rawValue + " tab, or drag to split"
            wire(control, source: .new(kind)); return control
        }
        historyButton = button("", "clock.arrow.circlepath", target: self, action: #selector(showHistory))
        historyButton.toolTip = "Claude Code chats in this worktree"
        historyButton.setAccessibilityLabel("Claude Code chat history")
        placementButton = button("", "sidebar.right", target: self, action: #selector(togglePlacement))
        tabCount = label("", size: 11, weight: .medium, color: .secondaryLabelColor)
        listSpacer = spacer()
        let bar = stack([tabScroll, tabCount, listSpacer, historyButton, placementButton, launcher(.shell, "terminal", #selector(addShell)),
                         launcher(.claude, "plus", #selector(addClaude))], gap: 4)
        bar.heightAnchor.constraint(greaterThanOrEqualToConstant: 30).isActive = true
        let row = padded(bar, x: 9, y: 2)
        actionRow = row
        preview.wantsLayer = true
        preview.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.24).cgColor
        preview.layer?.borderColor = NSColor.controlAccentColor.cgColor
        preview.layer?.borderWidth = 2; preview.layer?.cornerRadius = 5
        // The terminals and the tab list take all the height the tab row and its rule leave.
        let body = NSView()
        body.setContentHuggingPriority(.init(1), for: .vertical)
        body.setContentCompressionResistancePriority(.init(1), for: .vertical)
        let column = vertical([row, rule(), body])
        column.distribution = .fill
        pin(column, in: content)
        buildSide(in: body)
        NotificationCenter.default.addObserver(self, selector: #selector(placementChanged), name: TerminalTabPlacement.changed, object: nil)
        applyPlacement()
        let blank = button("New Claude Tab", "plus", target: self, action: #selector(addClaude))
        empty = NSView(); blank.translatesAutoresizingMaskIntoConstraints = false; empty.addSubview(blank)
        NSLayoutConstraint.activate([blank.centerXAnchor.constraint(equalTo: empty.centerXAnchor), blank.centerYAnchor.constraint(equalTo: empty.centerYAnchor)])
        pin(empty, in: page)
        if !restore.isEmpty {
            for saved in restore { newTab(.claude, title: saved.name, claudeSession: saved.session, notify: false) }
            if let first = tabs.first { activate(first) }
        } else if startWithClaude { addClaude() }
    }
    private func buildSide(in body: NSView) {
        page.translatesAutoresizingMaskIntoConstraints = false; body.addSubview(page)
        sideStack.orientation = .vertical; sideStack.alignment = .leading; sideStack.spacing = 3
        sideStack.translatesAutoresizingMaskIntoConstraints = false
        let list = TabListView(); list.translatesAutoresizingMaskIntoConstraints = false; list.addSubview(sideStack)
        sideScroll.documentView = list; sideScroll.drawsBackground = false
        sideScroll.hasVerticalScroller = true; sideScroll.autohidesScrollers = true
        let line = NSBox(); line.boxType = .separator
        // A separator box starts out horizontal and hugs its height; this one runs the list's full height.
        line.setContentHuggingPriority(.init(1), for: .vertical)
        line.setContentCompressionResistancePriority(.init(1), for: .vertical)
        let views: [NSView] = [line, sideScroll]
        views.forEach { $0.translatesAutoresizingMaskIntoConstraints = false; side.addSubview($0) }
        side.translatesAutoresizingMaskIntoConstraints = false; body.addSubview(side)
        sideHandle.translatesAutoresizingMaskIntoConstraints = false; body.addSubview(sideHandle)
        sideHandle.toolTip = "Drag to resize the tab list. Double-click to reset."
        sideHandle.setAccessibilityLabel("Resize terminal tab list")
        sideWidth = side.widthAnchor.constraint(equalToConstant: TerminalTabPlacement.width)
        pageToEdge = page.trailingAnchor.constraint(equalTo: body.trailingAnchor)
        pageToSide = page.trailingAnchor.constraint(equalTo: side.leadingAnchor)
        NSLayoutConstraint.activate([
            page.leadingAnchor.constraint(equalTo: body.leadingAnchor),
            page.topAnchor.constraint(equalTo: body.topAnchor), page.bottomAnchor.constraint(equalTo: body.bottomAnchor),
            side.topAnchor.constraint(equalTo: body.topAnchor), side.bottomAnchor.constraint(equalTo: body.bottomAnchor),
            side.trailingAnchor.constraint(equalTo: body.trailingAnchor), sideWidth,
            line.leadingAnchor.constraint(equalTo: side.leadingAnchor), line.widthAnchor.constraint(equalToConstant: 1),
            line.topAnchor.constraint(equalTo: side.topAnchor), line.bottomAnchor.constraint(equalTo: side.bottomAnchor),
            sideScroll.leadingAnchor.constraint(equalTo: line.trailingAnchor), sideScroll.trailingAnchor.constraint(equalTo: side.trailingAnchor),
            sideScroll.topAnchor.constraint(equalTo: side.topAnchor), sideScroll.bottomAnchor.constraint(equalTo: side.bottomAnchor),
            list.leadingAnchor.constraint(equalTo: sideScroll.contentView.leadingAnchor),
            list.topAnchor.constraint(equalTo: sideScroll.contentView.topAnchor),
            list.widthAnchor.constraint(equalTo: sideScroll.contentView.widthAnchor),
            sideStack.leadingAnchor.constraint(equalTo: list.leadingAnchor, constant: 6),
            sideStack.trailingAnchor.constraint(equalTo: list.trailingAnchor, constant: -6),
            sideStack.topAnchor.constraint(equalTo: list.topAnchor, constant: 6),
            sideStack.bottomAnchor.constraint(equalTo: list.bottomAnchor, constant: -6),
            sideHandle.centerXAnchor.constraint(equalTo: side.leadingAnchor), sideHandle.widthAnchor.constraint(equalToConstant: 6),
            sideHandle.topAnchor.constraint(equalTo: body.topAnchor), sideHandle.bottomAnchor.constraint(equalTo: body.bottomAnchor)
        ])
        var start = TerminalTabPlacement.defaultWidth
        sideHandle.began = { [weak self] in start = self?.sideWidth.constant ?? TerminalTabPlacement.defaultWidth }
        sideHandle.dragged = { [weak self] offset in
            guard let self else { return }
            let range = TerminalTabPlacement.widths
            let limit = min(range.upperBound, max(range.lowerBound, body.bounds.width - 300))
            // The list is on the right, so dragging left widens it.
            self.sideWidth.constant = min(limit, max(range.lowerBound, (start - offset).rounded()))
        }
        sideHandle.reset = { [weak self] in self?.sideWidth.constant = TerminalTabPlacement.defaultWidth }
        sideHandle.ended = { [weak self] in
            guard let self else { return }
            TerminalTabPlacement.width = self.sideWidth.constant
        }
    }

    @objc private func togglePlacement() { TerminalTabPlacement.toggle() }
    @objc private func placementChanged() { applyPlacement() }

    private func applyPlacement() {
        placement = TerminalTabPlacement.current
        let right = placement == .right
        sideWidth.constant = TerminalTabPlacement.width
        if right { pageToEdge.isActive = false; pageToSide.isActive = true }
        else { pageToSide.isActive = false; pageToEdge.isActive = true }
        side.isHidden = !right; sideHandle.isHidden = !right
        tabScroll.isHidden = right; listSpacer.isHidden = !right; tabCount.isHidden = !right
        placementButton.image = NSImage(systemSymbolName: right ? "rectangle.topthird.inset.filled" : "sidebar.right",
                                        accessibilityDescription: nil)
        placementButton.toolTip = right ? "Show tabs in a row on top" : "Show tabs in a list on the right"
        placementButton.setAccessibilityLabel(placementButton.toolTip)
        refreshTabs()
    }

    /// Statuses change often while processes start and stop, so the list redraws once per run of changes.
    private func statusChanged() {
        guard placement == .right, !refreshQueued else { return }
        refreshQueued = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.refreshQueued = false; self.refreshTabs()
        }
    }

    private func makePane(_ kind: TerminalKind, command: String? = nil, claudeSession: String? = nil) -> Pane {
        let pane = Pane(root: root, kind: kind, command: command, claudeSession: claudeSession)
        wire(pane.grip, source: .pane(pane))
        pane.changed = { [weak self] in self?.statusChanged() }
        pane.onClose = { [weak self, weak pane] in
            guard let self, let pane, let tab = self.selected,
                  tab.layout.panes.contains(where: { $0 === pane }) else { return }
            self.close(pane, in: tab)
        }
        pane.session.onFocus = { [weak self, weak pane] in
            guard let self, let pane, let tab = self.selected, tab.layout.panes.contains(where: { $0 === pane }) else { return }
            tab.active = pane; tab.layout.panes.forEach { $0.highlight($0 === pane) }
        }
        return pane
    }
    @discardableResult
    private func newTab(_ kind: TerminalKind, title: String? = nil, command: String? = nil,
                        claudeSession: String? = nil, notify: Bool = true, select: Bool = true) -> Pane {
        serial += 1
        let pane = makePane(kind, command: command, claudeSession: claudeSession)
        let name = title ?? "\(kind.rawValue) \(serial)"
        let tab = TerminalTab(name: name, pane: pane)
        if command != nil || title != nil { pane.customTabName = name }
        tabs.append(tab); pin(tab.holder, in: page); tab.render()
        if select || selected == nil { activate(tab) } else { tab.holder.isHidden = true; refreshTabs() }
        if notify { onChange?() }
        return pane
    }

    /// Opens a worktree process in its own tab without taking focus from the tab in use.
    func runProcess(_ command: String, title: String) -> TerminalSession {
        newTab(.shell, title: title, command: command, notify: false, select: false).session
    }

    func session(_ id: UUID) -> TerminalSession? {
        tabs.lazy.flatMap { $0.layout.panes }.first { $0.session.id == id }?.session
    }

    /// Selects the tab that shows this session.
    func show(_ id: UUID) {
        guard let tab = tabs.first(where: { $0.layout.panes.contains { $0.session.id == id } }),
              let pane = tab.layout.panes.first(where: { $0.session.id == id }) else { return }
        tab.active = pane; activate(tab)
    }

    func closeSession(_ id: UUID) {
        guard let tab = tabs.first(where: { $0.layout.panes.contains { $0.session.id == id } }),
              let pane = tab.layout.panes.first(where: { $0.session.id == id }) else { return }
        remove(pane, from: tab)
    }

    /// Pastes text into the selected Claude tab, or the first Claude tab, without pressing Return.
    @discardableResult
    func sendToClaude(_ text: String) -> Bool {
        let panes = tabs.flatMap { $0.layout.panes }.filter { $0.session.kind == .claude && $0.session.running }
        guard let target = (selected?.active).flatMap({ active in panes.first { $0 === active } }) ?? panes.first,
              let tab = tabs.first(where: { $0.layout.panes.contains { $0 === target } }) else { return false }
        target.session.send(text)
        tab.active = target; activate(tab)
        return true
    }

    /// The open Claude tabs, in tab order, for the next launch. A split tab saves each Claude pane.
    func savedClaudeTabs() -> [SavedClaudeTab] {
        tabs.flatMap { tab in
            tab.layout.panes.compactMap { pane in
                guard let session = pane.session.claudeSession else { return nil }
                let name = tab.layout.panes.count == 1 ? tab.name : pane.customTabName ?? tab.name
                return SavedClaudeTab(session: session, name: name)
            }
        }
    }

    /// Shows the tab that runs this conversation, or opens a new tab that resumes it.
    func openChat(_ chat: ClaudeChat) {
        if let tab = tabs.first(where: { $0.layout.panes.contains { $0.session.claudeSession == chat.id } }),
           let pane = tab.layout.panes.first(where: { $0.session.claudeSession == chat.id }) {
            tab.active = pane; activate(tab); return
        }
        newTab(.claude, title: chat.title, claudeSession: chat.id)
    }

    @objc func showHistory() {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let chats = ClaudeHistory.chats(for: root)
        let open = Set(tabs.flatMap { $0.layout.panes }.compactMap { $0.session.claudeSession })
        if chats.isEmpty {
            let none = NSMenuItem(title: "No Claude Code chats in this worktree yet", action: nil, keyEquivalent: "")
            none.isEnabled = false
            menu.addItem(none)
        } else {
            let heading = NSMenuItem(title: "Resume a Claude Code chat", action: nil, keyEquivalent: "")
            heading.isEnabled = false
            menu.addItem(heading)
        }
        let ago = RelativeDateTimeFormatter()
        ago.unitsStyle = .short
        for chat in chats {
            let item = NSMenuItem(title: chat.title, action: #selector(openChatItem(_:)), keyEquivalent: "")
            let title = NSMutableAttributedString(string: chat.title, attributes: [.font: NSFont.menuFont(ofSize: 0)])
            title.append(NSAttributedString(string: "   " + ago.localizedString(for: chat.updated, relativeTo: Date()),
                attributes: [.font: NSFont.menuFont(ofSize: NSFont.smallSystemFontSize),
                             .foregroundColor: NSColor.secondaryLabelColor]))
            item.attributedTitle = title
            item.target = self
            item.representedObject = chat.id
            item.toolTip = open.contains(chat.id) ? "Open in a tab" : "Resume in a new tab"
            item.state = open.contains(chat.id) ? .on : .off
            menu.addItem(item)
        }
        historyChats = chats
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: historyButton.bounds.height + 4), in: historyButton)
    }
    private var historyChats: [ClaudeChat] = []
    @objc private func openChatItem(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String, let chat = historyChats.first(where: { $0.id == id }) else { return }
        openChat(chat)
    }

    func runCommand(_ command: String, title: String?) -> TerminalRecord {
        let name = title ?? String(command.split(whereSeparator: \.isNewline).first?.prefix(48) ?? "Command")
        return newTab(.shell, title: name, command: command).session.commandSnapshot(tabName: name)
    }

    /// Every terminal in the worktree's tabs, in tab order: Claude Code and shell tabs too, without output.
    func terminalRecords() -> [TerminalRecord] {
        tabs.flatMap { tab in
            tab.layout.panes.map { pane -> TerminalRecord in
                let session = pane.session
                let title = tab.layout.panes.count == 1 ? tab.name : pane.customTabName ?? tab.name
                if session.command != nil {
                    var record = session.commandSnapshot(tabName: title)
                    record.kind = "command"
                    return record
                }
                let status = session.exited ? "exited" : session.running ? "running" : "starting"
                return TerminalRecord(id: session.id, title: title, command: "", worktree: root.path, status: status,
                                      exitCode: session.exited ? session.exitCode : nil, output: nil, truncated: nil,
                                      kind: session.kind == .claude ? "claude" : "shell")
            }
        }
    }

    func commandRecords(id: UUID? = nil, tailLines: Int? = nil) -> [TerminalRecord] {
        tabs.flatMap { tab in
            tab.layout.panes.compactMap { pane in
                let session = pane.session
                guard session.command != nil, id == nil || session.id == id else { return nil }
                return session.commandSnapshot(tabName: tab.name, tailLines: tailLines)
            }
        }
    }
    private func activate(_ tab: TerminalTab) {
        selected = tab; empty.isHidden = true
        for t in tabs { t.holder.isHidden = t !== tab }
        refreshTabs(); focus()
    }
    private func tabMenu(_ tab: TerminalTab) -> NSMenu {
        let menu = NSMenu()
        let rename = NSMenuItem(title: "Rename Tab…", action: #selector(renameTab(_:)), keyEquivalent: "")
        rename.target = self; rename.representedObject = tab
        menu.addItem(rename)
        let close = NSMenuItem(title: "Close Tab", action: #selector(closeTab(_:)), keyEquivalent: "")
        close.target = self; close.representedObject = tab
        menu.addItem(close)
        return menu
    }

    /// What a tab runs and whether it is still running, for the list.
    private func detail(_ tab: TerminalTab) -> (text: String, symbol: String, color: NSColor) {
        let panes = tab.layout.panes, session = tab.active.session
        let symbol = session.kind == .claude ? "sparkles" : session.command != nil ? "play.fill" : "terminal"
        let color: NSColor = session.running ? .systemGreen : session.exited ? .secondaryLabelColor : .systemOrange
        if panes.count > 1 {
            let running = panes.filter { $0.session.running }.count
            return ("\(panes.count) panes · \(running) running", symbol, color)
        }
        let what = session.command.map { String($0.split(whereSeparator: \.isNewline).first ?? "") } ?? session.kind.rawValue
        let state = session.running ? "running" : session.exited ? (session.exitCode.map { "exited \($0)" } ?? "stopped") : "starting"
        return (what + " · " + state, symbol, color)
    }

    private func listRow(_ tab: TerminalTab, index: Int, active: Bool) -> NSView {
        let info = detail(tab)
        let row = NSView(); row.wantsLayer = true; row.layer?.cornerRadius = 6
        if active {
            row.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.16).cgColor
            row.layer?.borderColor = NSColor.controlAccentColor.cgColor; row.layer?.borderWidth = 1.5
        }
        let icon = NSImageView(image: NSImage(systemSymbolName: info.symbol, accessibilityDescription: nil) ?? NSImage())
        icon.contentTintColor = info.color
        icon.setContentHuggingPriority(.required, for: .horizontal)
        icon.widthAnchor.constraint(equalToConstant: 16).isActive = true
        let name = label(tab.name, size: 12, weight: active ? .semibold : .regular)
        let sub = label(info.text, size: 10.5, color: .secondaryLabelColor)
        for field in [name, sub] {
            field.lineBreakMode = .byTruncatingTail
            field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        let text = stack([name, sub], .vertical, gap: 1)
        let line = padded(stack([icon, text], gap: 7), x: 8, y: 5)
        pin(line, in: row)
        let hit = TerminalDragButton(title: "", target: self, action: #selector(clickedTab(_:)))
        hit.isTransparent = true; hit.tag = index
        hit.toolTip = tab.name + " — " + info.text
        hit.setAccessibilityLabel(tab.name + ", " + info.text)
        hit.menu = tabMenu(tab)
        wire(hit, source: .tab(tab))
        pin(hit, in: row)
        return row
    }

    private func refreshTabs() {
        tabStrip.arrangedSubviews.forEach { tabStrip.removeArrangedSubview($0); $0.removeFromSuperview() }
        sideStack.arrangedSubviews.forEach { sideStack.removeArrangedSubview($0); $0.removeFromSuperview() }
        if placement == .right {
            let running = tabs.flatMap { $0.layout.panes }.filter { $0.session.running }.count
            tabCount.stringValue = tabs.isEmpty ? "No terminals" : "\(tabs.count) tab" + (tabs.count == 1 ? "" : "s") + " · \(running) running"
            for (index, tab) in tabs.enumerated() {
                let row = listRow(tab, index: index, active: tab === selected)
                sideStack.addArrangedSubview(row)
                row.widthAnchor.constraint(equalTo: sideStack.widthAnchor).isActive = true
                if tab === selected { DispatchQueue.main.async { row.scrollToVisible(row.bounds) } }
            }
            return
        }
        for (index, tab) in tabs.enumerated() {
            let count = tab.layout.panes.count
            let b = TerminalDragButton(title: tab.name + (count > 1 ? " · \(count)" : ""), target: self, action: #selector(clickedTab(_:)))
            wire(b, source: .tab(tab))
            let active = tab === selected
            b.tag = index; b.controlSize = .small; b.setButtonType(.toggle)
            b.state = active ? .on : .off
            if active {
                b.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
                b.wantsLayer = true
                b.layer?.cornerRadius = 5
                b.layer?.borderColor = NSColor.controlAccentColor.cgColor
                b.layer?.borderWidth = 2
            }
            b.toolTip = tab.name
            b.setAccessibilityLabel(tab.name)
            b.menu = tabMenu(tab)
            tabStrip.addArrangedSubview(b)
            if active { DispatchQueue.main.async { b.scrollToVisible(b.bounds) } }
        }
    }
    @objc private func renameTab(_ sender: NSMenuItem) {
        guard let tab = sender.representedObject as? TerminalTab,
              tabs.contains(where: { $0 === tab }), let window = content.window else { return }
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 270, height: 24))
        field.stringValue = tab.name
        field.setAccessibilityLabel("Tab name")
        let alert = NSAlert()
        alert.messageText = "Rename Terminal Tab"
        alert.accessoryView = field
        alert.addButton(withTitle: "Rename")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { [weak self, weak tab] result in
            guard let self, let tab, result == .alertFirstButtonReturn else { return }
            let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, self.tabs.contains(where: { $0 === tab }) else { return }
            tab.name = name
            if tab.layout.panes.count == 1 { tab.active.customTabName = name }
            self.refreshTabs()
            self.focus()
            self.onChange?()
        }
    }

    private enum DragID { case tab(UUID), pane(ObjectIdentifier), new(TerminalKind) }
    private func wire(_ button: TerminalDragButton, source: Source) {
        let id: DragID
        switch source {
        case .tab(let t): id = .tab(t.id)
        case .pane(let p): id = .pane(ObjectIdentifier(p))
        case .new(let k): id = .new(k)
        }
        button.moved = { [weak self] point in self?.drag(id, point: point, commit: false) }
        button.released = { [weak self] point in self?.drag(id, point: point, commit: true) }
    }
    private func drag(_ id: DragID, point: NSPoint?, commit: Bool) {
        preview.removeFromSuperview()
        guard let point, !content.isHiddenOrHasHiddenAncestor else { return }
        let source: Source
        switch id {
        case .new(let kind): source = .new(kind)
        case .tab(let id):
            guard let tab = tabs.first(where: { $0.id == id }) else { return }; source = .tab(tab)
        case .pane(let id):
            guard let pane = tabs.flatMap({ $0.layout.panes }).first(where: { ObjectIdentifier($0) == id }) else { return }
            source = .pane(pane)
        }
        let destination: Destination
        let region: NSRect
        if !side.isHidden, side.bounds.contains(side.convert(point, from: nil)) {
            let rows = sideStack.arrangedSubviews
            let index = rows.firstIndex { row in row.convert(point, from: nil).y > row.bounds.midY } ?? tabs.count
            destination = .bar(index)
            let list = content.convert(side.bounds, from: side)
            var y = list.maxY - 4
            if index < rows.count { y = content.convert(rows[index].bounds, from: rows[index]).maxY + 1.5 }
            else if let last = rows.last { y = content.convert(last.bounds, from: last).minY - 1.5 }
            region = NSRect(x: list.minX + 6, y: y - 1.5, width: list.width - 12, height: 3)
        } else if actionRow.bounds.contains(actionRow.convert(point, from: nil)) {
            let index = tabStrip.arrangedSubviews.firstIndex { control in
                control.convert(point, from: nil).x < control.bounds.midX
            } ?? tabs.count
            destination = .bar(index)
            let row = content.convert(actionRow.bounds, from: actionRow)
            var x = content.convert(tabScroll.bounds, from: tabScroll).minX
            if index < tabs.count {
                let control = tabStrip.arrangedSubviews[index]; x = content.convert(control.bounds, from: control).minX
            } else if let control = tabStrip.arrangedSubviews.last {
                x = content.convert(control.bounds, from: control).maxX
            }
            x = min(max(x, row.minX + 2), content.convert(tabScroll.bounds, from: tabScroll).maxX)
            region = NSRect(x: x, y: row.minY + 3, width: 3, height: row.height - 6)
        } else {
            guard let tab = selected, let pane = tab.layout.panes.first(where: {
                $0.view.bounds.contains($0.view.convert(point, from: nil))
            }), let edge = DockEdge.at(pane.view.convert(point, from: nil), in: pane.view.bounds, flipped: pane.view.isFlipped) else { return }
            if case .pane(let p) = source, pane === p { return }
            if case .tab(let t) = source, t === tab { return }
            destination = .edge(tab, pane, edge)
            region = content.convert(edge.preview(pane.view.bounds, flipped: pane.view.isFlipped), from: pane.view).insetBy(dx: 2, dy: 2)
        }
        if commit { place(source, at: destination) }
        else { preview.frame = region; content.addSubview(preview, positioned: .above, relativeTo: nil) }
    }

    private func place(_ source: Source, at destination: Destination) {
        let payload: PaneLayout, active: Pane
        var reusable: TerminalTab?
        var insertion: Int?
        if case .bar(let index) = destination { insertion = index }
        switch source {
        case .new(let kind):
            active = makePane(kind); payload = .leaf(active)
        case .tab(let tab):
            payload = tab.layout; active = tab.active; reusable = tab
        case .pane(let pane):
            guard let owner = tabs.first(where: { $0.layout.panes.contains(where: { $0 === pane }) }) else { return }
            payload = .leaf(pane); active = pane
            if let remaining = owner.layout.replacing(pane, with: nil) {
                owner.layout = remaining
                if owner.active === pane { owner.active = remaining.panes[0] }
                owner.render()
            } else { reusable = owner }
        }
        if let tab = reusable, let old = tabs.firstIndex(where: { $0 === tab }) {
            tabs.remove(at: old)
            if let index = insertion, old < index { insertion = index - 1 }
        }
        switch destination {
        case .bar:
            let tab: TerminalTab
            if let reusable {
                tab = reusable
            } else {
                serial += 1
                let name = active.customTabName ?? "\(active.session.kind.rawValue) \(serial)"
                tab = TerminalTab(name: name, pane: active)
                pin(tab.holder, in: page)
                tab.render()
            }
            tabs.insert(tab, at: min(insertion ?? tabs.count, tabs.count))
            activate(tab)
        case .edge(let tab, let target, let edge):
            reusable?.holder.removeFromSuperview()
            let neighbor = PaneLayout.leaf(target)
            let split = PaneLayout.split(vertical: edge.vertical, edge.first ? payload : neighbor, edge.first ? neighbor : payload)
            tab.layout = tab.layout.replacing(target, with: split)!
            tab.active = active; tab.render(); activate(tab)
        }
        onChange?()
    }
    @objc private func clickedTab(_ b: NSButton) { if tabs.indices.contains(b.tag) { activate(tabs[b.tag]) } }
    @objc func addClaude() { newTab(.claude) }
    @objc func addShell() { newTab(.shell) }
    @objc func splitRight() { split(vertical: true, kind: .shell) }
    @objc func splitBelow() { split(vertical: false, kind: .shell) }
    private func split(vertical: Bool, kind: TerminalKind) {
        guard let tab = selected else { newTab(kind); return }
        let pane = makePane(kind)
        tab.layout = tab.layout.replacing(tab.active, with: .split(vertical: vertical, .leaf(tab.active), .leaf(pane)))!
        tab.active = pane; tab.render(); refreshTabs(); focus()
        onChange?()
    }
    func cycle(_ delta: Int) {
        guard let selected, let index = tabs.firstIndex(where: { $0 === selected }) else { return }
        activate(tabs[(index + delta + tabs.count) % tabs.count])
    }
    func focus() {
        guard let tab = selected else { return }
        tab.active.session.focus(); tab.layout.panes.forEach { $0.highlight($0 === tab.active) }
    }
    @objc func closeActive() {
        guard let tab = selected else { return }
        close(tab.active, in: tab)
    }
    private func close(_ pane: Pane, in tab: TerminalTab) {
        if pane.session.running, let window = content.window {
            let alert = NSAlert(); alert.messageText = "Close this terminal?"
            alert.informativeText = "This stops the running \(pane.session.kind.rawValue) session in this pane."
            alert.addButton(withTitle: "Keep Open"); alert.addButton(withTitle: "Close Terminal")
            alert.beginSheetModal(for: window) { [weak self] answer in
                if answer == .alertSecondButtonReturn { self?.remove(pane, from: tab) }
            }
        } else { remove(pane, from: tab) }
    }
    @objc private func closeTab(_ sender: NSMenuItem) {
        guard let tab = sender.representedObject as? TerminalTab, tabs.contains(where: { $0 === tab }) else { return }
        if tab.layout.panes.contains(where: { $0.session.running }), let window = content.window {
            let alert = NSAlert()
            alert.messageText = "Close this tab?"
            alert.informativeText = "This stops the running terminal sessions in this tab."
            alert.addButton(withTitle: "Keep Open")
            alert.addButton(withTitle: "Close Tab")
            alert.beginSheetModal(for: window) { [weak self, weak tab] answer in
                if answer == .alertSecondButtonReturn, let tab { self?.removeTab(tab) }
            }
        } else { removeTab(tab) }
    }

    private func remove(_ pane: Pane, from tab: TerminalTab) {
        guard tab.layout.panes.contains(where: { $0 === pane }) else { return }
        guard let layout = tab.layout.replacing(pane, with: nil) else {
            removeTab(tab)
            return
        }
        pane.session.stop()
        if tab.active === pane { tab.active = layout.panes[0] }
        tab.layout = layout
        tab.render(); refreshTabs(); focus()
        onChange?()
    }

    private func removeTab(_ tab: TerminalTab) {
        guard let index = tabs.firstIndex(where: { $0 === tab }) else { return }
        tab.layout.panes.forEach { $0.session.stop() }
        tabs.remove(at: index); tab.holder.removeFromSuperview()
        if tabs.isEmpty {
            selected = nil; empty.isHidden = false; refreshTabs()
        } else if selected === tab {
            activate(tabs[min(index, tabs.count - 1)])
        } else {
            refreshTabs()
        }
        onChange?()
    }
    func stop() { for tab in tabs { tab.layout.panes.forEach { $0.session.stop() } } }

    /// When a running Claude Code tab last wrote output.
    var lastClaudeOutput: Date? {
        tabs.flatMap { $0.layout.panes }.filter { $0.session.kind == .claude && $0.session.running }
            .compactMap { $0.session.lastOutput }.max()
    }
    /// Claude Code tabs that are running or still starting.
    var openClaudeTabs: Int {
        tabs.flatMap { $0.layout.panes }.filter { $0.session.kind == .claude && !$0.session.exited }.count
    }
}
