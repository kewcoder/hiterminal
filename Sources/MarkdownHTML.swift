import Foundation

/// Turns Markdown into an HTML page for the Files preview, using Foundation's CommonMark/GFM parser.
/// The page runs with JavaScript turned off and a strict content policy, so raw HTML in the file only affects layout.
enum MarkdownHTML {
    static let extensions: Set<String> = ["md", "markdown", "mdown", "mkd", "mkdn"]
    static func isMarkdown(_ path: String) -> Bool { extensions.contains((path as NSString).pathExtension.lowercased()) }

    static func page(_ source: String, title: String) -> String {
        """
        <!doctype html><html><head><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src \(scheme): https: data:; style-src 'unsafe-inline'">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>\(escape(title))</title><style>\(style)</style></head>
        <body><article>\(body(source))</article></body></html>
        """
    }

    /// The scheme that serves images next to the Markdown file; see `MarkdownFiles`.
    static let scheme = "hiterminal-file"

    static func body(_ source: String) -> String {
        let options = AttributedString.MarkdownParsingOptions(allowsExtendedAttributes: false, interpretedSyntax: .full,
                                                              failurePolicy: .returnPartiallyParsedIfPossible)
        guard let document = try? AttributedString(markdown: source, options: options) else {
            return "<pre><code>" + escape(source) + "</code></pre>"
        }
        var html = "", heading: (level: Int, text: String, plain: String)?
        var open: [PresentationIntent.IntentType] = []
        var slugs: [String: Int] = [:]
        var taskChecked = false

        func close(_ kind: PresentationIntent.Kind) {
            switch kind {
            case .paragraph: html += "</p>"
            case .header:
                guard let h = heading else { return }
                var slug = h.plain.lowercased().unicodeScalars.filter {
                    CharacterSet.alphanumerics.contains($0) || $0 == " " || $0 == "-" || $0 == "_"
                }.map(String.init).joined().replacingOccurrences(of: " ", with: "-")
                if let used = slugs[slug] { slugs[slug] = used + 1; slug += "-\(used + 1)" } else { slugs[slug] = 0 }
                html += "<h\(h.level) id=\"\(escape(slug))\">\(h.text)</h\(h.level)>"; heading = nil
            case .orderedList: html += "</ol>"
            case .unorderedList: html += "</ul>"
            case .listItem: html += "</li>"
            case .codeBlock: html += "</code></pre>"
            case .blockQuote: html += "</blockquote>"
            case .table: html += "</tbody></table>"
            case .tableHeaderRow: html += "</tr></thead><tbody>"
            case .tableRow: html += "</tr>"
            case .tableCell: html += open.contains(where: { $0.kind == .tableHeaderRow }) ? "</th>" : "</td>"
            default: break
            }
        }
        func begin(_ kind: PresentationIntent.Kind, next: PresentationIntent.Kind?) {
            switch kind {
            case .paragraph: html += "<p>"
            case .header(let level): heading = (level, "", "")
            case .orderedList:
                if case .listItem(let ordinal)? = next, ordinal != 1 { html += "<ol start=\"\(ordinal)\">" } else { html += "<ol>" }
            case .unorderedList: html += "<ul>"
            case .listItem: html += "<li>"
            case .codeBlock(let language):
                let name = language?.trimmingCharacters(in: .whitespaces) ?? ""
                html += name.isEmpty ? "<pre><code>" : "<pre data-language=\"\(escape(name))\"><code>"
            case .blockQuote: html += "<blockquote>"
            case .thematicBreak: html += "<hr>"
            case .table: html += "<table><thead>"
            case .tableHeaderRow, .tableRow: html += "<tr>"
            case .tableCell(let column):
                let header = open.contains { $0.kind == .tableHeaderRow }
                var align = ""
                if case .table(let columns)? = open.first(where: { if case .table = $0.kind { return true }; return false })?.kind,
                   columns.indices.contains(column) {
                    switch columns[column].alignment {
                    case .center: align = " style=\"text-align:center\""
                    case .right: align = " style=\"text-align:right\""
                    default: break
                    }
                }
                html += (header ? "<th" : "<td") + align + ">"
            default: break
            }
        }

        for run in document.runs {
            let blocks = Array((run.presentationIntent?.components ?? []).reversed())
            var shared = 0
            while shared < open.count, shared < blocks.count, open[shared].identity == blocks[shared].identity { shared += 1 }
            while open.count > shared { let last = open.removeLast(); close(last.kind) }
            for i in shared..<blocks.count {
                open.append(blocks[i])
                begin(blocks[i].kind, next: i + 1 < blocks.count ? blocks[i + 1].kind : nil)
                if case .listItem = blocks[i].kind { taskChecked = false }
            }
            var text = String(document[run.range].characters)
            let style = run.inlinePresentationIntent ?? []
            if style.contains(.blockHTML) || style.contains(.inlineHTML) {
                html += text; continue
            }
            if open.last.map({ if case .thematicBreak = $0.kind { return true }; return false }) == true { continue }
            if case .codeBlock? = open.last?.kind {
                html += escape(text.hasSuffix("\n") ? String(text.dropLast()) : text); continue
            }
            // GitHub task lists: "- [ ] item" arrives as plain text at the start of a list item's paragraph.
            var prefix = ""
            if open.count >= 2, case .listItem = open[open.count - 2].kind, case .paragraph = open[open.count - 1].kind,
               html.hasSuffix("<li><p>"), let mark = ["[ ] ", "[x] ", "[X] "].first(where: { text.hasPrefix($0) }) {
                taskChecked = mark != "[ ] "
                text.removeFirst(4)
                html.removeLast("<li><p>".count); html += "<li class=\"task\"><p>"
                prefix = "<input type=\"checkbox\" disabled\(taskChecked ? " checked" : "")> "
            }
            var piece: String
            if let image = run.imageURL {
                piece = "<img src=\"\(escape(image.relativeString))\" alt=\"\(escape(text))\">"
            } else if style.contains(.lineBreak) {
                piece = "<br>"
            } else if style.contains(.softBreak) {
                piece = "\n"
            } else {
                piece = escape(text)
                if style.contains(.code) { piece = "<code>" + piece + "</code>" }
                if style.contains(.strikethrough) { piece = "<del>" + piece + "</del>" }
                if style.contains(.emphasized) { piece = "<em>" + piece + "</em>" }
                if style.contains(.stronglyEmphasized) { piece = "<strong>" + piece + "</strong>" }
            }
            if let link = run.link { piece = "<a href=\"\(escape(link.relativeString))\">" + piece + "</a>" }
            if heading != nil { heading!.text += prefix + piece; heading!.plain += text }
            else { html += prefix + piece }
        }
        while let last = open.popLast() { close(last.kind) }
        return html
    }

    static func escape(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.utf8.count)
        for c in text.unicodeScalars {
            switch c {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            default: out.unicodeScalars.append(c)
            }
        }
        return out
    }

    private static let style = """
    :root { color-scheme: light dark; --fg: #1f2328; --muted: #59636e; --line: #d1d9e0; --code: #f6f8fa; --link: #0969da; --quote: #59636e; }
    @media (prefers-color-scheme: dark) { :root { --fg: #e6e6e6; --muted: #9198a1; --line: #3d444d; --code: #262a30; --link: #4493f8; --quote: #9198a1; } }
    html { background: Canvas; }
    body { margin: 0; color: var(--fg); font: 14px/1.6 -apple-system, BlinkMacSystemFont, "Helvetica Neue", sans-serif; }
    article { max-width: 860px; padding: 24px 32px 48px; overflow-wrap: break-word; }
    h1, h2, h3, h4, h5, h6 { margin: 24px 0 12px; line-height: 1.25; font-weight: 600; }
    h1 { font-size: 2em; padding-bottom: .3em; border-bottom: 1px solid var(--line); }
    h2 { font-size: 1.5em; padding-bottom: .3em; border-bottom: 1px solid var(--line); }
    h3 { font-size: 1.25em; } h4 { font-size: 1em; } h5 { font-size: .875em; } h6 { font-size: .85em; color: var(--muted); }
    article > :first-child { margin-top: 0; }
    p, ul, ol, blockquote, pre, table { margin: 0 0 16px; }
    li > p { margin: 0; } li + li { margin-top: .25em; } ul, ol { padding-left: 2em; }
    li.task { list-style: none; } li.task input { margin: 0 .35em 0 -1.4em; vertical-align: middle; }
    a { color: var(--link); text-decoration: none; } a:hover { text-decoration: underline; }
    code { font: 85%/1.45 ui-monospace, "SF Mono", Menlo, monospace; background: var(--code); padding: .2em .4em; border-radius: 6px; }
    pre { background: var(--code); padding: 14px 16px; border-radius: 6px; overflow: auto; }
    pre code { background: none; padding: 0; font-size: 12.5px; white-space: pre; }
    blockquote { margin-left: 0; padding: 0 1em; color: var(--quote); border-left: .25em solid var(--line); }
    hr { height: 2px; border: 0; background: var(--line); margin: 24px 0; }
    table { border-collapse: collapse; display: block; overflow: auto; max-width: 100%; }
    th, td { border: 1px solid var(--line); padding: 6px 13px; } th { font-weight: 600; }
    tr:nth-child(2n) td { background: var(--code); }
    img { max-width: 100%; }
    """
}
