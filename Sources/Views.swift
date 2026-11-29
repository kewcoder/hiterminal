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

final class DiffPane: NSObject {
    let content = NSView()
    private let files = NSPopUpButton()
    private let text = NSTextView()
    private let note = label("", size: 12, color: .secondaryLabelColor)
    private var offsets: [Int] = []
    private var fileRow = NSView()
    var refresh: (() -> Void)?
    private var previous: [Patch] = []

    override init() {
        super.init()
        files.target = self; files.action = #selector(jump)
        files.setAccessibilityLabel("Jump to file")
        let reload = button("", "arrow.clockwise", target: self, action: #selector(reload))
        reload.toolTip = "Refresh diff"
        let title = padded(stack([label("Working Changes", size: 19, weight: .semibold), spacer(), reload]))
        fileRow = padded(stack([files, spacer()]), y: 5)
        files.widthAnchor.constraint(lessThanOrEqualTo: fileRow.widthAnchor, constant: -36).isActive = true
        let scroll = textScroll(text)
        text.layoutManager?.allowsNonContiguousLayout = true
        pin(vertical([title, fileRow, rule(), scroll, rule(), padded(note, y: 7)]), in: content)
    }
    func display(_ patches: [Patch], message: String, force: Bool = false) {
        note.stringValue = message; note.toolTip = message
        if !force && previous.count == patches.count && zip(previous, patches).allSatisfy({ $0.name == $1.name && $0.status == $1.status && $0.text == $1.text }) { return }
        previous = patches; offsets = []; files.removeAllItems(); fileRow.isHidden = patches.isEmpty
        let output = NSMutableAttributedString()
        let font = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
        let green = NSColor.systemGreen, red = NSColor.systemRed
        files.addItems(withTitles: patches.map { "\($0.status)   \($0.name)" })
        for patch in patches {
            offsets.append(output.length)
            output.append(NSAttributedString(string: "\(patch.status)   \(patch.name)\n\n", attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .semibold), .foregroundColor: NSColor.labelColor]))
            let rendered = patch.text.utf8.count > 450_000
                ? String(decoding: patch.text.utf8.prefix(450_000), as: UTF8.self) + "\n… File preview truncated …\n" : patch.text
            var run = ""
            var runColor = NSColor.labelColor
            for line in rendered.split(separator: "\n", omittingEmptySubsequences: false) {
                let color: NSColor
                if line.hasPrefix("+++") || line.hasPrefix("---") { color = .secondaryLabelColor }
                else if line.hasPrefix("+") { color = green }
                else if line.hasPrefix("-") { color = red }
                else if line.hasPrefix("@@") { color = .systemPurple }
                else { color = .labelColor }
                if color != runColor, !run.isEmpty {
                    output.append(NSAttributedString(string: run, attributes: [.font: font, .foregroundColor: runColor]))
                    run.removeAll(keepingCapacity: true)
                }
                runColor = color
                run.append(contentsOf: line)
                run.append("\n")
            }
            output.append(NSAttributedString(string: run, attributes: [.font: font, .foregroundColor: runColor]))
            output.append(NSAttributedString(string: "\n"))
        }
        let origin = text.enclosingScrollView?.contentView.bounds.origin ?? .zero
        text.textStorage?.setAttributedString(output)
        if !force { text.enclosingScrollView?.contentView.scroll(to: origin) }
        else { text.scrollToBeginningOfDocument(nil) }
    }
    @objc private func jump() {
        let i = files.indexOfSelectedItem
        guard offsets.indices.contains(i) else { return }
        let range = NSRange(location: offsets[i], length: 1)
        text.setSelectedRange(range); text.scrollRangeToVisible(range)
    }
    @objc private func reload() { refresh?() }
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
