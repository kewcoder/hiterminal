import AppKit
import CryptoKit

/// Notes kept for each worktree, as plain text files outside the repository so they never reach Git.
enum NotesStore {
    static var folder: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Hiterminal/notes", isDirectory: true)
    }

    /// One file per worktree path: its folder name for reading, and a hash of the whole path to keep it unique.
    static func file(for path: String) -> URL {
        let digest = SHA256.hash(data: Data(path.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
        let name = URL(fileURLWithPath: path).lastPathComponent.unicodeScalars
            .map { CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_" ? String($0) : "-" }.joined()
        return folder.appendingPathComponent("\(name.prefix(60))-\(digest).md")
    }

    static func load(_ path: String) -> String {
        (try? String(contentsOf: file(for: path), encoding: .utf8)) ?? ""
    }

    /// Writes the note, or deletes the file when the note is empty.
    static func save(_ text: String, for path: String) throws {
        let file = file(for: path)
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            try? FileManager.default.removeItem(at: file); return
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    static func hasNote(_ path: String) -> Bool { FileManager.default.fileExists(atPath: file(for: path).path) }
}

/// The Notes pane on the right of the window: a reminder for the worktree that is open, saved as you type.
final class NotesPane: NSObject, NSTextViewDelegate {
    let content = NSView()
    private let text = NSTextView()
    private let subtitle = label("", size: 11, color: .secondaryLabelColor)
    private let placeholder = label("Reminders for this workspace", size: 13, color: .tertiaryLabelColor)
    private var path: String?
    private var pending: DispatchWorkItem?
    /// Called after a note is saved, with whether the worktree now has one.
    var saved: ((String, Bool) -> Void)?

    override init() {
        super.init()
        let scroll = textScroll(text, editable: true)
        text.font = .systemFont(ofSize: 13)
        text.textContainerInset = NSSize(width: 12, height: 12)
        text.usesFindBar = true
        text.isAutomaticSpellingCorrectionEnabled = false
        text.isContinuousSpellCheckingEnabled = true
        text.isAutomaticLinkDetectionEnabled = true
        text.delegate = self
        text.setAccessibilityLabel("Notes for this workspace")
        subtitle.lineBreakMode = .byTruncatingMiddle
        let header = padded(vertical([label("Notes", size: 13, weight: .semibold), subtitle]), x: 12, y: 9)
        pin(vertical([header, rule(), scroll]), in: content)
        placeholder.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(placeholder)
        NSLayoutConstraint.activate([
            placeholder.leadingAnchor.constraint(equalTo: scroll.leadingAnchor, constant: 17),
            placeholder.topAnchor.constraint(equalTo: scroll.topAnchor, constant: 12)
        ])
        content.wantsLayer = true
        content.layer?.backgroundColor = NSColor.textBackgroundColor.cgColor
        show(nil)
    }

    /// Shows the note of the worktree at `path`, saving the one that was open first.
    func show(_ path: String?) {
        guard path != self.path || path == nil else { return }
        flush()
        self.path = path
        text.string = path.map(NotesStore.load) ?? ""
        text.undoManager?.removeAllActions()
        text.isEditable = path != nil
        subtitle.stringValue = path.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "Open a workspace to keep notes"
        subtitle.toolTip = path
        placeholder.isHidden = path == nil || !text.string.isEmpty
    }

    func focus() { if path != nil { content.window?.makeFirstResponder(text) } }

    func textDidChange(_ notification: Notification) {
        placeholder.isHidden = !text.string.isEmpty
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.flush() }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
    }

    /// Saves the open note now. Called before switching worktrees and when the app quits.
    func flush() {
        pending?.cancel(); pending = nil
        guard let path else { return }
        let value = text.string
        guard value != NotesStore.load(path) else { return }
        do {
            try NotesStore.save(value, for: path)
            saved?(path, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        } catch {
            subtitle.stringValue = "Could not save: " + error.localizedDescription
        }
    }
}
