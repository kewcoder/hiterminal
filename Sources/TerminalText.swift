import Foundation

/// Text Hiterminal gives its terminals: the locale they run in, and what a file dropped on them types.
enum TerminalText {
    /// The `LANG` terminals need when Hiterminal was started without one, as apps opened from the Finder are.
    /// Without a UTF-8 locale, tools such as `pbcopy`, which Claude Code uses to copy, read UTF-8 as Mac Roman,
    /// so a copied "🔑 •" pastes as "üîë ‚Ä¢". Terminal.app sets it the same way. Nil when a locale is already set.
    static func lang(environment: [String: String] = ProcessInfo.processInfo.environment,
                     locale: String = Locale.current.identifier,
                     available: (String) -> Bool = { FileManager.default.fileExists(atPath: "/usr/share/locale/" + $0) }) -> String? {
        for key in ["LC_ALL", "LC_CTYPE", "LANG"] where !(environment[key] ?? "").isEmpty { return nil }
        let base = locale.split(separator: "@").first.map(String.init) ?? locale
        let parts = base.split(separator: "_")
        if parts.count >= 2 {
            let candidate = "\(parts[0])_\(parts[parts.count - 1]).UTF-8"
            if available(candidate) { return candidate }
        }
        return "en_US.UTF-8"
    }

    /// What dropping files or links on a terminal types: each path escaped as Terminal.app does, so a shell and
    /// Claude Code both read it as one argument, then a space.
    static func dropped(_ urls: [URL]) -> String? {
        let parts = urls.map { $0.isFileURL ? escape($0.path) : $0.absoluteString }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " ") + " "
    }

    /// A link clicked in a terminal, when it is a web address the browser should open. Anything else a program
    /// prints, such as file: or app links, is refused so a click cannot launch an app.
    static func webAddress(_ text: String?) -> URL? {
        guard let text, text.count <= 8192, let url = URL(string: text),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else { return nil }
        return url
    }

    static func escape(_ path: String) -> String {
        let special = Set(" \t\n\\'\"`$&|;<>()[]{}*?!#~")
        return String(path.flatMap { special.contains($0) ? ["\\", $0] : [$0] })
    }
}
