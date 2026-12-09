import AppKit
import WebKit
import Darwin

enum TerminalKind: String { case claude = "Claude Code", shell = "Shell" }

/// The terminal's web view, which also takes files and links dropped on it and types their paths.
final class TerminalWebView: WKWebView {
    var dropped: ((String) -> Void)?

    override init(frame: CGRect, configuration: WKWebViewConfiguration) {
        super.init(frame: frame, configuration: configuration)
        registerForDraggedTypes([.fileURL, .URL])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private func text(_ info: NSDraggingInfo) -> String? {
        let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL] ?? []
        return TerminalText.dropped(urls)
    }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        text(sender) != nil && dropped != nil ? .copy : super.draggingEntered(sender)
    }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        text(sender) != nil && dropped != nil ? .copy : super.draggingUpdated(sender)
    }
    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        text(sender) != nil && dropped != nil ? true : super.prepareForDragOperation(sender)
    }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let value = text(sender), let dropped else { return super.performDragOperation(sender) }
        dropped(value)
        return true
    }
    override func concludeDragOperation(_ sender: NSDraggingInfo?) {
        if let sender, text(sender) != nil, dropped != nil { return }
        super.concludeDragOperation(sender)
    }
}

final class TerminalSession: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    let view: TerminalWebView
    let kind: TerminalKind
    var onFocus: (() -> Void)?
    let root: URL
    let command: String?
    /// The Claude Code session this tab runs. A new tab starts it with `--session-id`; once Claude Code has
    /// written its transcript, every later start, after a restart or an app relaunch, uses `--resume`.
    let claudeSession: String?
    let id = UUID()
    private var commandOutput = Data()
    private var transcriptTruncated = false
    var status = "Starting terminal…" { didSet { onStatus?() } }
    var onStatus: (() -> Void)?
    private(set) var exited = false
    /// When the process last wrote output, for telling whether Claude Code is working.
    private(set) var lastOutput: Date?
    private(set) var needsExecutable = false
    private var wantsFocus = false
    private var ready = false
    private var master: Int32 = -1, pid: pid_t = -1
    private var cols: UInt16 = 90, rows: UInt16 = 30
    private var source: DispatchSourceRead?
    private let inputQueue = DispatchQueue(label: "Hiterminal.terminal.input")
    private var pending = Data(), sending = false
    private var suspended = false
    private var processExit: Int32?
    private var endedOutput = false

    init(root: URL, kind: TerminalKind, command: String? = nil, claudeSession: String? = nil) {
        self.kind = kind
        self.root = root
        self.command = command
        self.claudeSession = kind == .claude && command == nil
            ? (claudeSession.flatMap { ClaudeHistory.isSessionID($0) ? $0.lowercased() : nil } ?? UUID().uuidString.lowercased())
            : nil
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        view = TerminalWebView(frame: .zero, configuration: config)
        super.init()
        view.navigationDelegate = self
        // A dropped file types its path, as in Terminal.app; Claude Code then reads or attaches it.
        view.dropped = { [weak self] text in self?.send(text); self?.focus() }
        config.userContentController.add(self, name: "pty")
        view.underPageBackgroundColor = NSColor(calibratedWhite: 0.118, alpha: 1)
        guard let page = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "Terminal") else {
            status = "Terminal resources are missing."; return
        }
        view.loadFileURL(page, allowingReadAccessTo: page.deletingLastPathComponent())
    }

    static func executable() -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let paths = (ProcessInfo.processInfo.environment["PATH"] ?? "").components(separatedBy: ":")
        let guessed = [home + "/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", home + "/.bun/bin"] + paths
        let candidates = [UserDefaults.standard.string(forKey: "claudeExecutable")].compactMap { $0 }
            + guessed.filter { $0.hasPrefix("/") }.map { $0 + "/claude" }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    func start() {
        guard ready, pid < 0, source == nil else { return }
        exited = false
        processExit = nil
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        let loginShell = shell.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: shell) ? shell : "/bin/zsh"
        guard let file = (kind == .shell ? loginShell : Self.executable()) else {
            needsExecutable = true; status = "Claude Code executable not found"; return
        }
        needsExecutable = false
        if let command {
            pid = cw_start_command(file, root.path, cols, rows, command, &master)
        } else if let session = claudeSession {
            let flag = ClaudeHistory.exists(session, root: root) ? "--resume" : "--session-id"
            pid = cw_start_claude(file, root.path, cols, rows, flag, session, &master)
        } else {
            pid = cw_start(file, root.path, cols, rows, kind == .shell ? 1 : 0, &master)
        }
        guard pid > 0 else { exited = true; status = "Could not start the terminal"; return }
        endedOutput = false
        let child = pid, fd = master
        let reader = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        source = reader
        var block = [UInt8](repeating: 0, count: 32768)
        reader.setEventHandler { [weak self] in
            guard let self else { return }
            let n = read(fd, &block, block.count)
            if n > 0 {
                let bytes = block.prefix(n)
                if self.command != nil {
                    self.commandOutput.append(contentsOf: bytes)
                    let excess = self.commandOutput.count - 64 * 1024
                    if excess > 0 {
                        self.commandOutput.removeFirst(excess)
                        self.transcriptTruncated = true
                    }
                }
                self.lastOutput = Date()
                self.pending.append(contentsOf: bytes)
                if self.pending.count >= 256 * 1024 && !self.suspended {
                    self.source?.suspend(); self.suspended = true
                }
                self.flush()
            } else if n == 0 || (errno != EAGAIN && errno != EINTR) {
                self.closeReader()
                self.endedOutput = true
                self.finishIfNeeded()
            }
        }
        reader.setCancelHandler { close(fd) }
        reader.resume()
        DispatchQueue.global().async { [weak self] in
            var result: Int32 = 0
            while waitpid(child, &result, 0) < 0 && errno == EINTR {}
            let code = (result & 0x7f) == 0 ? result >> 8 : 128 + (result & 0x7f)
            DispatchQueue.main.async {
                guard let self, self.pid == child else { return }
                self.processExit = code
                self.finishIfNeeded()
            }
        }
        status = kind.rawValue + " running"
    }

    private func finishIfNeeded() {
        guard endedOutput, let code = processExit else { return }
        pid = -1; exited = true; status = "\(kind.rawValue) exited · \(code)"
    }

    private func closeReader() {
        if suspended { source?.resume(); suspended = false }
        source?.cancel(); source = nil; master = -1
    }

    private func flush() {
        guard !sending, !pending.isEmpty else { return }
        let packet = pending.prefix(65536).base64EncodedString()
        pending.removeFirst(min(65536, pending.count)); sending = true
        view.callAsyncJavaScript("await window.cwTerminal.write(data)", arguments: ["data": packet],
                                 in: nil, in: .page) { [weak self] _ in
            guard let self else { return }
            self.sending = false
            if self.suspended && self.pending.count < 128 * 1024 {
                self.source?.resume(); self.suspended = false
            }
            self.flush()
        }
    }

    func focus() {
        wantsFocus = true
        guard ready, !view.isHiddenOrHasHiddenAncestor, view.window != nil else { return }
        wantsFocus = false
        view.window?.makeFirstResponder(view)
        view.evaluateJavaScript("window.cwTerminal?.focus()")
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let msg = message.body as? [String: Any] else { return }
        switch msg["kind"] as? String {
        case "focus": onFocus?()
        case "open":
            if let url = TerminalText.webAddress(msg["url"] as? String) { NSWorkspace.shared.open(url) }
        case "ready":
            ready = true; start(); if wantsFocus { focus() }
        case "resize":
            let newCols = UInt16(clamping: max(2, msg["cols"] as? Int ?? 80))
            let newRows = UInt16(clamping: max(1, msg["rows"] as? Int ?? 24))
            guard cols != newCols || rows != newRows else { return }
            cols = newCols; rows = newRows
            if master >= 0 { cw_resize(master, cols, rows) }
        case "input":
            guard master >= 0, let string = msg["text"] as? String else { return }
            let fd = fcntl(master, F_DUPFD_CLOEXEC, 3)
            guard fd >= 0 else { return }
            let data = Data(string.utf8)
            inputQueue.async {
                defer { close(fd) }
                data.withUnsafeBytes { buffer in
                    guard let address = buffer.baseAddress else { return }
                    var offset = 0
                    while offset < buffer.count {
                        let n = write(fd, address.advanced(by: offset), buffer.count - offset)
                        if n > 0 { offset += n; continue }
                        if n < 0 && errno == EINTR { continue }
                        if n < 0 && errno == EAGAIN {
                            var item = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                            if poll(&item, 1, 5000) > 0 { continue }
                        }
                        break
                    }
                }
            }
        default: break
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let page = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "Terminal")
        decisionHandler(action.targetFrame?.isMainFrame == true && action.request.url == page ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        status = "Could not load the terminal · \(error.localizedDescription)"
    }

    func commandSnapshot(tabName: String, tailLines: Int? = nil) -> TerminalRecord {
        var output: String?
        var truncated = transcriptTruncated
        if let tailLines {
            let text = String(decoding: commandOutput, as: UTF8.self)
                .replacingOccurrences(of: #"\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)|\x1b\[[0-?]*[ -/]*[@-~]|\x1b[@-_]"#,
                                      with: "", options: .regularExpression)
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
            let body = text.hasSuffix("\n") ? text.dropLast() : text[...]
            let lines = body.split(separator: "\n", omittingEmptySubsequences: false)
            truncated = truncated || lines.count > tailLines
            output = lines.suffix(tailLines).joined(separator: "\n")
        }
        let phase = exited ? (processExit == nil ? "failed" : "exited") : running ? "running" : "starting"
        return TerminalRecord(id: id, title: tabName, command: command ?? "", worktree: root.path,
                              status: phase, exitCode: exited ? processExit : nil, output: output,
                              truncated: tailLines == nil ? nil : truncated)
    }

    var running: Bool { pid > 0 && processExit == nil }
    var exitCode: Int32? { processExit }

    /// Ends the process but keeps the tab and its scrollback, so `start()` can run the command again.
    func terminate() {
        guard running else { return }
        let foreground = master >= 0 ? tcgetpgrp(master) : -1
        if foreground > 0 && foreground != pid { kill(-foreground, SIGHUP) }
        kill(-pid, SIGHUP)
    }

    /// Types text into the terminal as if the person had pasted it.
    func send(_ text: String) {
        guard master >= 0, !text.isEmpty else { return }
        let fd = fcntl(master, F_DUPFD_CLOEXEC, 3)
        guard fd >= 0 else { return }
        let data = Data(("\u{1b}[200~" + text + "\u{1b}[201~").utf8)
        inputQueue.async {
            defer { close(fd) }
            data.withUnsafeBytes { buffer in
                guard let address = buffer.baseAddress else { return }
                var offset = 0
                while offset < buffer.count {
                    let n = write(fd, address.advanced(by: offset), buffer.count - offset)
                    if n > 0 { offset += n } else if n < 0 && (errno == EINTR || errno == EAGAIN) { continue } else { break }
                }
            }
        }
    }

    func stop() {
        if running {
            let foreground = master >= 0 ? tcgetpgrp(master) : -1
            if foreground > 0 && foreground != pid { kill(-foreground, SIGHUP) }
            kill(-pid, SIGHUP)
        }
        closeReader()
        view.configuration.userContentController.removeScriptMessageHandler(forName: "pty")
    }
}
