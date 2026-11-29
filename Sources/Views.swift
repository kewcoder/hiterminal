import AppKit
import CoreServices

let graphite = NSColor(srgbRed: 0.09, green: 0.095, blue: 0.10, alpha: 1)
let accent = NSColor(srgbRed: 0.86, green: 0.48, blue: 0.34, alpha: 1)

func label(_ text: String, size: CGFloat = 13, weight: NSFont.Weight = .regular,
           color: NSColor = .labelColor, mono: Bool = false) -> NSTextField {
    let field = NSTextField(labelWithString: text)
    field.font = mono ? .monospacedSystemFont(ofSize: size, weight: weight) : .systemFont(ofSize: size, weight: weight)
    field.textColor = color; field.lineBreakMode = .byTruncatingMiddle
    return field
}

func stack(_ views: [NSView], _ axis: NSUserInterfaceLayoutOrientation = .horizontal, gap: CGFloat = 10) -> NSStackView {
    let result = NSStackView(views: views)
    result.orientation = axis; result.alignment = axis == .horizontal ? .centerY : .leading
    result.spacing = gap; result.detachesHiddenViews = true
    return result
}

func pin(_ subview: NSView, in parent: NSView, inset: CGFloat = 0) {
    subview.translatesAutoresizingMaskIntoConstraints = false; parent.addSubview(subview)
    NSLayoutConstraint.activate([
        subview.leadingAnchor.constraint(equalTo: parent.leadingAnchor, constant: inset),
        subview.trailingAnchor.constraint(equalTo: parent.trailingAnchor, constant: -inset),
        subview.topAnchor.constraint(equalTo: parent.topAnchor, constant: inset),
        subview.bottomAnchor.constraint(equalTo: parent.bottomAnchor, constant: -inset)
    ])
}

func spacer() -> NSView {
    let result = NSView()
    result.setContentHuggingPriority(.init(1), for: .horizontal)
    result.setContentCompressionResistancePriority(.init(1), for: .horizontal)
    return result
}

func button(_ title: String, _ symbol: String? = nil, target: AnyObject, action: Selector) -> NSButton {
    let b = NSButton(title: title, target: target, action: action)
    b.bezelStyle = .rounded
    if let symbol {
        b.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        b.imagePosition = title.isEmpty ? .imageOnly : .imageLeading
    }
    return b
}

func rule() -> NSView {
    let line = NSBox(); line.boxType = .separator
    line.heightAnchor.constraint(equalToConstant: 1).isActive = true
    return line
}

func vertical(_ rows: [NSView]) -> NSStackView {
    let s = stack(rows, .vertical, gap: 0)
    rows.forEach { $0.widthAnchor.constraint(equalTo: s.widthAnchor).isActive = true }
    return s
}

func padded(_ child: NSView, x: CGFloat = 16, y: CGFloat = 12) -> NSView {
    let box = NSView()
    child.translatesAutoresizingMaskIntoConstraints = false; box.addSubview(child)
    NSLayoutConstraint.activate([
        child.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: x),
        child.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -x),
        child.topAnchor.constraint(equalTo: box.topAnchor, constant: y),
        child.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -y)
    ])
    return box
}

func textScroll(_ text: NSTextView, editable: Bool = false) -> NSScrollView {
    let scroll = NSScrollView()
    scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true; scroll.drawsBackground = true
    text.isEditable = editable; text.isSelectable = true; text.isRichText = false; text.usesFindBar = !editable
    text.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
    text.isAutomaticQuoteSubstitutionEnabled = false; text.isAutomaticDashSubstitutionEnabled = false
    text.isAutomaticTextReplacementEnabled = false; text.isAutomaticSpellingCorrectionEnabled = false
    text.isContinuousSpellCheckingEnabled = false; text.isAutomaticLinkDetectionEnabled = false
    text.isAutomaticDataDetectionEnabled = false; text.isGrammarCheckingEnabled = false
    if #available(macOS 15, *) { text.writingToolsBehavior = .none }
    text.allowsUndo = editable; text.textContainerInset = NSSize(width: 10, height: 12)
    text.isVerticallyResizable = true; text.isHorizontallyResizable = false
    text.autoresizingMask = [.width]; text.textContainer?.widthTracksTextView = true
    text.minSize = .zero; text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
    scroll.documentView = text
    scroll.setContentHuggingPriority(.init(1), for: .vertical)
    return scroll
}

final class ChangeWatch {
    private var stream: FSEventStreamRef?
    private let callback: () -> Void
    init(paths: [String], callback: @escaping () -> Void) {
        self.callback = callback
        var ctx = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                       retain: nil, release: nil, copyDescription: nil)
        stream = FSEventStreamCreate(nil, { _, info, _, _, _, _ in
            if let info { Unmanaged<ChangeWatch>.fromOpaque(info).takeUnretainedValue().callback() }
        }, &ctx, paths as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
        0.35, FSEventStreamCreateFlags(kFSEventStreamCreateFlagWatchRoot))
        if let stream { FSEventStreamSetDispatchQueue(stream, .main); FSEventStreamStart(stream) }
    }
    deinit {
        if let stream { FSEventStreamStop(stream); FSEventStreamInvalidate(stream); FSEventStreamRelease(stream) }
    }
}

/// A thin strip on a pane's edge that resizes it: drag to change the width, double-click to reset it.
final class ResizeHandle: NSView {
    /// The horizontal distance from where the drag started.
    var dragged: ((CGFloat) -> Void)?
    var began: (() -> Void)?
    var ended: (() -> Void)?
    var reset: (() -> Void)?

    override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeLeftRight) }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 { reset?(); ended?(); return }
        guard let window else { return }
        let start = event.locationInWindow.x
        began?()
        while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            dragged?(next.locationInWindow.x - start)
            if next.type == .leftMouseUp { break }
        }
        ended?()
    }
}

final class FileTextView: NSTextView {
    var newline = "\n"
    override func insertNewline(_ sender: Any?) {
        insertText(newline, replacementRange: selectedRange())
    }
}

/// Colors for code in the diff, close to Xcode's default themes, for light and dark appearances.
enum CodeColors {
    static func dynamic(_ light: UInt32, _ dark: UInt32) -> NSColor {
        func color(_ hex: UInt32) -> NSColor {
            NSColor(srgbRed: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255,
                    blue: CGFloat(hex & 0xff) / 255, alpha: 1)
        }
        return NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? color(dark) : color(light) }
    }
    static let keyword = dynamic(0x9B2393, 0xFF7AB2)
    static let string = dynamic(0xC41A16, 0xFF8170)
    static let comment = dynamic(0x5D6C79, 0x7F8C98)
    static let number = dynamic(0x1C00CF, 0xD9C97C)
    static let type = dynamic(0x0B4F79, 0x5DD8FF)
    static let function = dynamic(0x326D74, 0x67B7A4)
    static let variable = dynamic(0x6C36A9, 0xB281EB)
    static let attribute = dynamic(0x815F03, 0xE5C07B)

    static func color(_ kind: TokenKind) -> NSColor {
        switch kind {
        case .keyword: return keyword
        case .string: return string
        case .comment: return comment
        case .number: return number
        case .type, .tag: return type
        case .function: return function
        case .variable: return variable
        case .attribute: return attribute
        case .punctuation: return .secondaryLabelColor
        }
    }
}

extension NSAttributedString.Key {
    /// The background of a whole diff line, drawn across the view's width.
    static let diffLine = NSAttributedString.Key("HiterminalDiffLine")
}

/// Fills each line marked with `.diffLine` across the full width, under the text and the selection.
final class DiffLayoutManager: NSLayoutManager {
    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        if let storage = textStorage {
            let characters = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
            storage.enumerateAttribute(.diffLine, in: characters) { value, range, _ in
                guard let color = value as? NSColor else { return }
                color.setFill()
                enumerateLineFragments(forGlyphRange: glyphRange(forCharacterRange: range, actualCharacterRange: nil)) { rect, _, _, _, _ in
                    rect.offsetBy(dx: origin.x, dy: origin.y).insetBy(dx: -origin.x, dy: 0).fill()
                }
            }
        }
        super.drawBackground(forGlyphRange: glyphsToShow, at: origin)
    }
}

final class DiffPane: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    let content = NSView()
    private let list = NSTableView()
    private let fileTitle = label("", size: 12, weight: .medium, mono: true)
    private var openButton: NSButton!
    private let hint = label("No working changes", size: 13, color: .secondaryLabelColor)
    private let text: NSTextView = {
        let storage = NSTextStorage(), layout = DiffLayoutManager()
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        layout.addTextContainer(container)
        return NSTextView(frame: .zero, textContainer: container)
    }()
    private let note = label("", size: 11, color: .secondaryLabelColor)
    private var detail = NSView()
    var refresh: (() -> Void)?
    /// Opens a changed file in Files.
    var openFile: ((String) -> Void)?
    private var patches: [Patch] = []
    private var selectedName: String?
    private var shownText: String?
    private var choosing = false

    override init() {
        super.init()
        let reload = button("", "arrow.clockwise", target: self, action: #selector(reload))
        reload.toolTip = "Refresh diff"
        let title = padded(stack([label("Changes", size: 19, weight: .semibold), spacer(), reload]))
        let column = NSTableColumn(identifier: .init("file"))
        list.addTableColumn(column); list.headerView = nil; list.rowHeight = 25
        list.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        list.dataSource = self; list.delegate = self
        list.target = self; list.doubleAction = #selector(openSelected)
        list.setAccessibilityLabel("Changed files")
        let menu = NSMenu()
        menu.addItem(withTitle: "Open in Files", action: #selector(openSelected), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Copy Path", action: #selector(copyPath), keyEquivalent: "").target = self
        list.menu = menu
        let listScroll = NSScrollView(); listScroll.documentView = list
        listScroll.hasVerticalScroller = true; listScroll.autohidesScrollers = true
        note.maximumNumberOfLines = 2; note.lineBreakMode = .byWordWrapping
        let navigator = NSView()
        pin(vertical([title, rule(), listScroll, rule(), padded(note, y: 7)]), in: navigator)

        openButton = button("Open in Files", "doc.text", target: self, action: #selector(openSelected))
        let header = padded(stack([fileTitle, spacer(), openButton], gap: 6))
        let scroll = textScroll(text)
        text.layoutManager?.allowsNonContiguousLayout = true
        pin(vertical([header, rule(), scroll]), in: detail)

        let divider = NSBox(); divider.boxType = .separator
        for view in [navigator, divider, detail] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
            view.topAnchor.constraint(equalTo: content.topAnchor).isActive = true
            view.bottomAnchor.constraint(equalTo: content.bottomAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            navigator.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            navigator.widthAnchor.constraint(equalToConstant: 250),
            divider.leadingAnchor.constraint(equalTo: navigator.trailingAnchor),
            divider.widthAnchor.constraint(equalToConstant: 1),
            detail.leadingAnchor.constraint(equalTo: divider.trailingAnchor),
            detail.trailingAnchor.constraint(equalTo: content.trailingAnchor)
        ])
        hint.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(hint)
        NSLayoutConstraint.activate([hint.centerXAnchor.constraint(equalTo: detail.centerXAnchor),
                                     hint.centerYAnchor.constraint(equalTo: detail.centerYAnchor)])
        display([], message: "")
    }

    func display(_ patches: [Patch], message: String, force: Bool = false) {
        note.stringValue = message; note.toolTip = message
        let same = self.patches.count == patches.count
            && zip(self.patches, patches).allSatisfy { $0.name == $1.name && $0.status == $1.status && $0.text == $1.text }
        if same && !force { return }
        self.patches = patches
        choosing = true
        list.reloadData()
        let index = patches.firstIndex { $0.name == selectedName } ?? (patches.isEmpty ? nil : 0)
        if let index { list.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false); list.scrollRowToVisible(index) }
        choosing = false
        showSelected(force: force)
    }

    private var selected: Patch? {
        let row = list.selectedRow
        return patches.indices.contains(row) ? patches[row] : nil
    }

    /// Shows the selected file's diff. A refresh of the same file keeps the scroll position.
    private func showSelected(force: Bool = false) {
        detail.isHidden = selected == nil; hint.isHidden = selected != nil
        hint.stringValue = note.stringValue.isEmpty || !patches.isEmpty ? "No working changes" : note.stringValue
        guard let patch = selected else { selectedName = nil; shownText = nil; text.string = ""; return }
        let sameFile = patch.name == selectedName
        selectedName = patch.name
        fileTitle.stringValue = patch.name; fileTitle.toolTip = patch.name
        openButton.isEnabled = Self.openablePath(patch) != nil
        guard force || !sameFile || patch.text != shownText else { return }
        shownText = patch.text
        let origin = text.enclosingScrollView?.contentView.bounds.origin ?? .zero
        text.textStorage?.setAttributedString(Self.render(patch))
        if sameFile && !force { text.enclosingScrollView?.contentView.scroll(to: origin) }
        else { text.scrollToBeginningOfDocument(nil) }
    }

    /// The worktree path Files can open for a patch: the new name of a rename, nothing for a deleted file.
    static func openablePath(_ patch: Patch) -> String? {
        guard patch.status != "D", patch.name != "Combined patch", patch.name != "Non-UTF-8 path" else { return nil }
        return patch.name.components(separatedBy: " → ").last
    }

    func numberOfRows(in tableView: NSTableView) -> Int { patches.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let patch = patches[row]
        let path = Self.openablePath(patch) ?? patch.name.components(separatedBy: " → ").last ?? patch.name
        let name = (path as NSString).lastPathComponent, folder = (path as NSString).deletingLastPathComponent
        let code = patch.status == "?" ? "U" : patch.status
        let color: NSColor = ["A": .systemGreen, "U": .systemGreen, "D": .systemRed, "R": .systemBlue, "C": .systemBlue][code] ?? .systemOrange
        let badge = label(code, size: 11, weight: .bold, color: color, mono: true)
        badge.widthAnchor.constraint(equalToConstant: 12).isActive = true
        let title = label(name, size: 12)
        title.lineBreakMode = .byTruncatingTail
        let place = label(folder, size: 11, color: .secondaryLabelColor)
        place.lineBreakMode = .byTruncatingHead
        place.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        let cell = NSTableCellView()
        cell.toolTip = ["M": "Modified", "A": "Added", "D": "Deleted", "R": "Renamed", "C": "Copied", "U": "Untracked",
                        "T": "Type changed"][code].map { "\($0) · \(patch.name)" } ?? patch.name
        pin(padded(stack([badge, title, place, spacer()], gap: 6), x: 6, y: 0), in: cell)
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) { if !choosing { showSelected() } }

    @objc private func openSelected() {
        let row = list.clickedRow >= 0 ? list.clickedRow : list.selectedRow
        guard patches.indices.contains(row), let path = Self.openablePath(patches[row]) else { NSSound.beep(); return }
        openFile?(path)
    }
    @objc private func copyPath() {
        let row = list.clickedRow >= 0 ? list.clickedRow : list.selectedRow
        guard patches.indices.contains(row) else { return }
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(patches[row].name, forType: .string)
    }
    @objc private func reload() { refresh?() }

    private static let addedLine = NSColor.systemGreen.withAlphaComponent(0.14)
    private static let removedLine = NSColor.systemRed.withAlphaComponent(0.14)
    private static let hunkLine = NSColor.systemBlue.withAlphaComponent(0.08)

    /// One file's patch: added and removed lines on green and red across the width, code colored by its language.
    static func render(_ patch: Patch) -> NSAttributedString {
        var source = patch.text.utf8.count > 450_000
            ? String(decoding: patch.text.utf8.prefix(450_000), as: UTF8.self) + "\n… File preview truncated …\n" : patch.text
        // The file's name heads the view, so Git's own header lines before the first hunk add nothing.
        if let hunk = source.range(of: "\n@@") ?? (source.hasPrefix("@@") ? source.startIndex..<source.startIndex : nil) {
            let head = source[..<hunk.lowerBound].split(separator: "\n", omittingEmptySubsequences: false).filter { line in
                !(line.hasPrefix("diff ") || line.hasPrefix("index ") || line.hasPrefix("--- ") || line.hasPrefix("+++ "))
            }
            let rest = source[hunk.lowerBound...].drop { $0 == "\n" }
            source = (head.isEmpty ? "" : head.joined(separator: "\n") + "\n") + rest
        }
        let rendered = source
        let font = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
        let result = NSMutableAttributedString(string: rendered, attributes: [.font: font, .foregroundColor: NSColor.labelColor])
        let language = CodeLanguage.detect(patch.name)
        var old = HighlightState(), new = HighlightState()
        var location = 0
        result.beginEditing()
        for line in rendered.split(separator: "\n", omittingEmptySubsequences: false) {
            let text = String(line), length = (text as NSString).length
            defer { location += length + 1 }
            let whole = NSRange(location: location, length: min(length + 1, result.length - location))
            guard length > 0 else { continue }
            let first = text.first!
            if text.hasPrefix("+++") || text.hasPrefix("---") || text.hasPrefix("diff ") || text.hasPrefix("index ")
                || text.hasPrefix("\\") || text.hasPrefix("new file") || text.hasPrefix("deleted file")
                || text.hasPrefix("similarity") || text.hasPrefix("rename ") || text.hasPrefix("old mode") || text.hasPrefix("new mode") {
                result.addAttribute(.foregroundColor, value: NSColor.secondaryLabelColor, range: whole)
                continue
            }
            if text.hasPrefix("@@") {
                result.addAttributes([.foregroundColor: NSColor.systemPurple, .diffLine: hunkLine], range: whole)
                old = HighlightState(); new = HighlightState()
                continue
            }
            guard first == "+" || first == "-" || first == " " else { continue }
            if first != " " {
                result.addAttribute(.diffLine, value: first == "+" ? addedLine : removedLine, range: whole)
                result.addAttribute(.foregroundColor, value: first == "+" ? NSColor.systemGreen : NSColor.systemRed,
                                    range: NSRange(location: location, length: 1))
            }
            guard let language else { continue }
            var state = first == "-" ? old : new
            for token in SyntaxHighlighter.tokens(String(text.dropFirst()), language, &state) {
                result.addAttribute(.foregroundColor, value: CodeColors.color(token.kind),
                                    range: NSRange(location: location + 1 + token.range.location, length: token.range.length))
            }
            switch first {
            case "-": old = state
            case "+": new = state
            default: new = state; old = state
            }
        }
        result.endEditing()
        return result
    }
}

final class FileEditor: NSObject, NSTextViewDelegate {
    let content = NSView()
    private let filename = label("", size: 12, weight: .medium, mono: true)
    private let editor = FileTextView()
    private let status = label("", size: 12, color: .secondaryLabelColor)
    private var saveButton: NSButton!, compareButton: NSButton!, reloadButton: NSButton!
    private var draft: FileDraft?
    private var comparison: NSWindow?
    private let preview = MarkdownPreview()
    private let mode = NSSegmentedControl(labels: ["Preview", "Edit"], trackingMode: .selectOne, target: nil, action: nil)
    private var textArea: NSScrollView!
    /// Whether each Markdown file shows its rendered preview, as last chosen in this session.
    private var previewing: [String: Bool] = [:]
    var didEdit: (() -> Void)?
    /// Opens another worktree file, for links in the Markdown preview.
    var openPath: ((String) -> Void)? {
        get { preview.openPath } set { preview.openPath = newValue }
    }
    override init() {
        super.init()
        editor.delegate = self
        saveButton = button("Save", target: self, action: #selector(save))
        compareButton = button("Compare", target: self, action: #selector(compare))
        reloadButton = button("Reload", target: self, action: #selector(reloadDisk))
        mode.target = self; mode.action = #selector(switchMode); mode.controlSize = .small
        mode.setAccessibilityLabel("Markdown view")
        mode.setToolTip("Rendered Markdown", forSegment: 0); mode.setToolTip("Edit the file as text", forSegment: 1)
        let title = padded(stack([filename, spacer(), mode, compareButton, reloadButton, saveButton], gap: 6))
        textArea = textScroll(editor, editable: true)
        pin(vertical([title, rule(), textArea, preview.view, rule(), padded(status, y: 7)]), in: content)
    }
    func show(_ draft: FileDraft?, path: String, error: String? = nil) {
        self.draft = draft; filename.stringValue = path; filename.toolTip = path
        editor.undoManager?.removeAllActions()
        editor.string = draft?.text ?? ""; editor.newline = draft?.insertionNewline ?? "\n"
        editor.isEditable = draft != nil; refresh()
        if let error {
            status.stringValue = "Read-only"; status.toolTip = error
            editor.string = error
        }
        showMode()
    }
    /// Markdown files open rendered unless the draft has unsaved edits or the file does not exist yet.
    private var showsPreview: Bool {
        guard let draft, MarkdownHTML.isMarkdown(draft.relativePath) else { return false }
        return previewing[draft.relativePath] ?? (!draft.dirty && draft.baseline != nil)
    }
    private func showMode() {
        let markdown = draft.map { MarkdownHTML.isMarkdown($0.relativePath) } ?? false
        let rendered = showsPreview
        mode.isHidden = !markdown; mode.selectedSegment = rendered ? 0 : 1
        textArea.isHidden = rendered; preview.view.isHidden = !rendered
        if rendered, let draft { preview.render(draft.text, path: draft.relativePath, root: draft.root) }
        else if !markdown { preview.clear() }
    }
    @objc private func switchMode() {
        guard let draft else { return }
        previewing[draft.relativePath] = mode.selectedSegment == 0
        showMode()
        if mode.selectedSegment == 1 { content.window?.makeFirstResponder(editor) }
    }
    /// Switches the open Markdown file between its preview and the text editor.
    func toggleMarkdown() {
        guard !mode.isHidden else { return }
        mode.selectedSegment = mode.selectedSegment == 0 ? 1 : 0
        switchMode()
    }
    func checkDisk() {
        guard let draft else { return }
        do {
            if try draft.disk() != draft.baseline {
                if draft.dirty { draft.conflicted = true; refresh() }
                else { try draft.reload(); show(draft, path: draft.relativePath) }
            }
        } catch { status.stringValue = error.localizedDescription }
    }
    private func refresh() {
        let conflict = draft?.conflicted == true
        compareButton.isHidden = !conflict; reloadButton.isHidden = !conflict
        saveButton.isEnabled = draft != nil && !conflict
        status.stringValue = conflict ? "Changed on disk · Draft kept" : draft?.dirty == true ? "Unsaved changes" :
            draft?.baseline == nil ? "New file · Save to create" : "Saved"
        status.toolTip = status.stringValue
    }
    @objc func save() {
        guard let draft else { return }
        do { try draft.save(); refresh(); didEdit?() }
        catch { refresh(); status.stringValue = error.localizedDescription; status.toolTip = status.stringValue }
    }
    func textDidChange(_ notification: Notification) { draft?.text = editor.string; refresh(); didEdit?() }
    @objc private func reloadDisk() {
        guard let draft, let window = content.window else { return }
        let alert = NSAlert()
        alert.messageText = "Reload \(draft.url.lastPathComponent) from disk?"
        alert.informativeText = "This discards the unsaved draft for this file."
        alert.addButton(withTitle: "Keep Draft"); alert.addButton(withTitle: "Reload")
        alert.beginSheetModal(for: window) { [weak self] result in
            guard result == .alertSecondButtonReturn, let self else { return }
            do { try draft.reload(); self.show(draft, path: draft.relativePath) }
            catch { self.status.stringValue = error.localizedDescription }
        }
    }
    @objc private func compare() {
        guard let draft, let window = content.window else { return }
        do {
            let disk = try FileDraft.decoded(draft.disk()).components(separatedBy: .newlines)
            let local = draft.text.components(separatedBy: .newlines)
            let changes = local.difference(from: disk)
            var removed = Set<Int>(), inserted = Set<Int>()
            for change in changes {
                switch change {
                case .insert(let i, _, _): inserted.insert(i)
                case .remove(let i, _, _): removed.insert(i)
                }
            }
            func column(_ name: String, _ lines: [String], _ highlighted: Set<Int>, _ color: NSColor) -> NSView {
                let field = NSTextView(), scroll = textScroll(field)
                let output = NSMutableAttributedString()
                for (i, line) in lines.enumerated() {
                    output.append(NSAttributedString(string: (highlighted.contains(i) ? "▏ " : "  ") + line + "\n",
                        attributes: [.foregroundColor: highlighted.contains(i) ? color : .labelColor,
                                     .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)]))
                }
                field.textStorage?.setAttributedString(output)
                return vertical([padded(label(name, weight: .semibold)), rule(), scroll])
            }
            let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 400),
                                 styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            sheet.title = draft.url.lastPathComponent; sheet.isRestorable = false
            let sides = stack([column("On disk", disk, removed, .systemRed), column("Your draft", local, inserted, .systemGreen)], gap: 1)
            sides.distribution = .fillEqually; sides.alignment = .height
            let done = button("Done", target: self, action: #selector(closeCompare)); done.keyEquivalent = "\r"
            pin(vertical([sides, rule(), padded(stack([spacer(), done]), y: 6)]), in: sheet.contentView!)
            comparison = sheet; window.beginSheet(sheet)
        } catch { status.stringValue = error.localizedDescription }
    }
    @objc private func closeCompare() {
        if let sheet = comparison { sheet.sheetParent?.endSheet(sheet) }
        comparison = nil
    }
}
