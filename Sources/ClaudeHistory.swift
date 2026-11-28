import Foundation

/// A Claude Code tab that Hiterminal reopens with `claude --resume` the next time the worktree opens.
struct SavedClaudeTab: Codable, Equatable {
    var session: String
    var name: String
}

/// One past Claude Code conversation in a worktree, read from Claude Code's own transcripts.
struct ClaudeChat: Equatable {
    let id: String
    let title: String
    let updated: Date
}

/// Reads the transcripts Claude Code keeps under `~/.claude/projects/<encoded worktree path>/<session id>.jsonl`.
/// Claude Code owns these files; Hiterminal only reads them.
enum ClaudeHistory {
    static var configFolder: URL {
        if let custom = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"], !custom.isEmpty {
            return URL(fileURLWithPath: (custom as NSString).expandingTildeInPath, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude", isDirectory: true)
    }

    /// Claude Code names a project's folder after its path, with every character other than a letter or digit
    /// replaced by `-`: `/Users/me/my app` becomes `-Users-me-my-app`.
    static func encode(_ path: String) -> String {
        String(path.unicodeScalars.map { scalar -> Character in
            scalar.isASCII && CharacterSet.alphanumerics.contains(scalar) ? Character(scalar) : "-"
        })
    }

    /// Claude Code names the folder after the real path of its working directory, so a worktree opened through a
    /// symlink (`/tmp` is `/private/tmp`) must be resolved the same way.
    static func folder(for root: URL, config: URL = configFolder) -> URL {
        var path = root.path
        if let real = realpath(path, nil) { path = String(cString: real); free(real) }
        return config.appendingPathComponent("projects", isDirectory: true).appendingPathComponent(encode(path), isDirectory: true)
    }

    static func isSessionID(_ value: String) -> Bool {
        UUID(uuidString: value) != nil
    }

    static func exists(_ id: String, root: URL, config: URL = configFolder) -> Bool {
        isSessionID(id) && FileManager.default.fileExists(atPath: folder(for: root, config: config)
            .appendingPathComponent(id + ".jsonl").path)
    }

    /// The worktree's conversations, newest first.
    static func chats(for root: URL, limit: Int = 30, config: URL = configFolder) -> [ClaudeChat] {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isRegularFileKey]
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: folder(for: root, config: config), includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else { return [] }
        let transcripts: [(URL, Date)] = entries.compactMap { url in
            guard url.pathExtension == "jsonl", isSessionID(url.deletingPathExtension().lastPathComponent),
                  let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { return nil }
            return (url, values.contentModificationDate ?? .distantPast)
        }
        var chats: [ClaudeChat] = []
        for (url, date) in transcripts.sorted(by: { $0.1 > $1.1 }) where chats.count < limit {
            guard let title = title(of: url) else { continue }
            chats.append(ClaudeChat(id: url.deletingPathExtension().lastPathComponent, title: title, updated: date))
        }
        return chats
    }

    /// The name Claude Code shows for a conversation: a `/rename` title, else its generated title, else the first
    /// prompt. A transcript with none of them has no conversation yet and returns nil.
    static func title(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let window = 256 * 1024
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: size > UInt64(window) ? size - UInt64(window) : 0)
        let tail = lines(handle.readDataToEndOfFile())
        if let named = lastValue(in: tail, type: "custom-title", key: "customTitle")
            ?? lastValue(in: tail, type: "ai-title", key: "aiTitle") {
            return named
        }
        try? handle.seek(toOffset: 0)
        let head = lines(handle.readData(ofLength: window))
        if let named = lastValue(in: head, type: "custom-title", key: "customTitle")
            ?? lastValue(in: head, type: "ai-title", key: "aiTitle") {
            return named
        }
        for line in head where line.contains("\"type\":\"user\"") {
            guard let record = object(line), record["isMeta"] as? Bool != true,
                  let message = record["message"] as? [String: Any], let text = promptText(message["content"]) else { continue }
            return text
        }
        return nil
    }

    private static func lines(_ data: Data) -> [String] {
        String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
    }

    private static func object(_ line: String) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any]
    }

    private static func lastValue(in lines: [String], type: String, key: String) -> String? {
        for line in lines.reversed() where line.contains("\"type\":\"\(type)\"") {
            if let value = object(line)?[key] as? String, let clean = tidy(value) { return clean }
        }
        return nil
    }

    private static func promptText(_ content: Any?) -> String? {
        let text: String?
        if let string = content as? String {
            text = string
        } else if let parts = content as? [[String: Any]] {
            text = parts.first { $0["type"] as? String == "text" }?["text"] as? String
        } else {
            text = nil
        }
        guard let text else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Slash commands, command output and injected context are not what the person typed.
        guard !trimmed.hasPrefix("<"), !trimmed.hasPrefix("Caveat:") else { return nil }
        return tidy(trimmed)
    }

    private static func tidy(_ text: String) -> String? {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init)?
            .trimmingCharacters(in: .whitespaces) ?? ""
        guard !line.isEmpty else { return nil }
        return line.count > 80 ? String(line.prefix(79)) + "…" : line
    }
}
