import Foundation

/// The languages the diff view colors, from a file name.
enum CodeLanguage: Equatable {
    case php, javascript, typescript, vue, rust, css, json, html

    static func detect(_ path: String) -> CodeLanguage? {
        let name = (path as NSString).lastPathComponent.lowercased()
        switch (name as NSString).pathExtension {
        case "php", "phtml": return .php
        case "js", "jsx", "mjs", "cjs": return .javascript
        case "ts", "tsx", "mts", "cts": return .typescript
        case "vue": return .vue
        case "rs": return .rust
        case "css", "scss", "less", "pcss": return .css
        case "json", "jsonc", "lock": return name.hasSuffix(".lock") && name != "composer.lock" ? nil : .json
        case "html", "htm", "svelte": return .html
        default: return nil
        }
    }
}

enum TokenKind: Equatable { case keyword, string, comment, number, type, function, variable, tag, attribute, punctuation }

/// What carries from one line to the next: an open block comment or string, a tag whose attributes continue, and
/// which part of a Vue file the line is in.
struct HighlightState: Equatable {
    enum Section: Equatable { case unknown, markup, script, style }
    var comment: String?
    var quote: Character?
    var inTag = false
    var section: Section = .unknown
}

/// A line-by-line tokenizer for reading code in diffs. It is not a parser: it finds keywords, strings, comments,
/// numbers, types, calls, PHP variables and markup, which is what makes a hunk readable.
enum SyntaxHighlighter {
    typealias Token = (range: NSRange, kind: TokenKind)

    static func tokens(_ line: String, _ language: CodeLanguage, _ state: inout HighlightState) -> [Token] {
        let text = line as NSString
        var out: [Token] = []
        let all = NSRange(location: 0, length: text.length)
        switch language {
        case .php: code(text, all, .php, &state, &out)
        case .javascript: code(text, all, .javascript, &state, &out)
        case .typescript: code(text, all, .typescript, &state, &out)
        case .rust: code(text, all, .rust, &state, &out)
        case .css: code(text, all, .css, &state, &out)
        case .json: code(text, all, .json, &state, &out)
        case .html: markup(text, all, script: .javascript, vue: false, &state, &out)
        case .vue: markup(text, all, script: .typescript, vue: true, &state, &out)
        }
        return out
    }

    // MARK: Code

    enum Script { case php, javascript, typescript, rust, css, json }

    private static let keywords: [Script: Set<String>] = {
        let js: Set<String> = ["await", "async", "break", "case", "catch", "class", "const", "continue", "debugger", "default",
                               "delete", "do", "else", "export", "extends", "false", "finally", "for", "from", "function",
                               "if", "import", "in", "instanceof", "let", "new", "null", "of", "return", "static", "super",
                               "switch", "this", "throw", "true", "try", "typeof", "undefined", "var", "void", "while",
                               "with", "yield", "get", "set", "as"]
        let ts = js.union(["abstract", "any", "boolean", "declare", "enum", "implements", "interface", "keyof", "namespace",
                           "never", "number", "object", "private", "protected", "public", "readonly", "satisfies",
                           "string", "symbol", "type", "unknown", "infer", "is", "override"])
        let php: Set<String> = ["abstract", "and", "array", "as", "break", "callable", "case", "catch", "class", "clone",
                                "const", "continue", "declare", "default", "do", "echo", "else", "elseif", "empty",
                                "enddeclare", "endfor", "endforeach", "endif", "endswitch", "endwhile", "enum", "extends",
                                "false", "final", "finally", "fn", "for", "foreach", "function", "global", "goto", "if",
                                "implements", "include", "include_once", "instanceof", "insteadof", "interface", "isset",
                                "list", "match", "namespace", "new", "null", "or", "print", "private", "protected",
                                "public", "readonly", "require", "require_once", "return", "self", "parent", "static",
                                "switch", "throw", "trait", "true", "try", "unset", "use", "var", "while", "xor", "yield",
                                "int", "float", "bool", "string", "void", "mixed", "never", "iterable", "object"]
        let rust: Set<String> = ["as", "async", "await", "break", "const", "continue", "crate", "dyn", "else", "enum",
                                 "extern", "false", "fn", "for", "if", "impl", "in", "let", "loop", "match", "mod", "move",
                                 "mut", "pub", "ref", "return", "self", "Self", "static", "struct", "super", "trait", "true",
                                 "type", "unsafe", "use", "where", "while", "i8", "i16", "i32", "i64", "i128", "isize",
                                 "u8", "u16", "u32", "u64", "u128", "usize", "f32", "f64", "bool", "char", "str"]
        return [.javascript: js, .typescript: ts, .php: php, .rust: rust, .css: ["important", "media", "import", "supports",
                "keyframes", "apply", "tailwind", "layer", "extend", "include", "mixin", "use"], .json: ["true", "false", "null"]]
    }()

    private static let patterns: [Script: NSRegularExpression] = {
        let number = #"\b(?:0x[0-9A-Fa-f_]+|\d[\d_]*(?:\.\d+)?(?:[eE][+-]?\d+)?)(?:[iu](?:8|16|32|64|128|size)|f32|f64|n)?\b"#
        let double = #""(?:\\.|[^"\\])*(?:"|$)"#, single = #"'(?:\\.|[^'\\])*(?:'|$)"#
        let word = #"[A-Za-z_][A-Za-z0-9_]*"#
        func make(_ parts: [String]) -> NSRegularExpression {
            try! NSRegularExpression(pattern: parts.map { "(" + $0 + ")" }.joined(separator: "|"))
        }
        // Groups: 1 line comment, 2 block comment, 3 string, 4 template, 5 rust char, 6 lifetime, 7 number,
        // 8 variable, 9 word, 10 css property or json key, 11 css hex colour.
        let none = "(?!x)x"
        let js = make([#"//.*"#, #"/\*.*?(?:\*/|$)"#, double + "|" + single, #"`(?:\\.|[^`\\])*(?:`|$)"#, none, none,
                       number, #"#[A-Za-z_]\w*"#, word, none, none])
        return [
            .javascript: js, .typescript: js,
            .php: make([#"//.*|#(?!\[).*"#, #"/\*.*?(?:\*/|$)"#, double + "|" + single, none, none, none, number,
                        #"\$[A-Za-z_]\w*"#, word, none, none]),
            .rust: make([#"//.*"#, #"/\*.*?(?:\*/|$)"#, double, none, #"'(?:\\.|[^\\'])'"#, #"'[A-Za-z_]\w*"#, number,
                         none, word, none, none]),
            .css: make([none, #"/\*.*?(?:\*/|$)"#, double + "|" + single, none, none, none,
                        #"-?\b\d+(?:\.\d+)?(?:px|rem|em|%|vh|vw|s|ms|deg|fr)?\b"#, #"--[\w-]+|\$[\w-]+"#, #"@[\w-]+"#,
                        #"[\w-]+(?=\s*:(?!:))"#, #"#[0-9A-Fa-f]{3,8}\b"#]),
            .json: make([none, none, double, none, none, none, number, none, word, #""(?:\\.|[^"\\])*"(?=\s*:)"#, none])
        ]
    }()

    /// Tokens of code in `range`, continuing an open block comment or template string from the line before.
    static func code(_ text: NSString, _ range: NSRange, _ script: Script, _ state: inout HighlightState, _ out: inout [Token]) {
        var start = range.location
        let end = NSMaxRange(range)
        if let close = state.comment {
            let found = text.range(of: close, range: NSRange(location: start, length: end - start))
            let stop = found.location == NSNotFound ? end : NSMaxRange(found)
            out.append((NSRange(location: start, length: stop - start), .comment))
            if found.location == NSNotFound { return }
            state.comment = nil; start = stop
        }
        if let quote = state.quote {
            var i = start, closed = false
            while i < end {
                let c = text.character(at: i)
                if c == 92 { i += 2; continue }
                if c == UInt16(quote.asciiValue ?? 96) { i += 1; closed = true; break }
                i += 1
            }
            out.append((NSRange(location: start, length: min(i, end) - start), .string))
            if !closed { return }
            state.quote = nil; start = i
        }
        guard start < end, let regex = patterns[script] else { return }
        let words = keywords[script] ?? []
        var afterDeclaration = false
        for match in regex.matches(in: text as String, range: NSRange(location: start, length: end - start)) {
            let r = match.range
            if match.range(at: 1).location != NSNotFound { out.append((r, .comment)) }
            else if match.range(at: 2).location != NSNotFound {
                out.append((r, .comment))
                if !text.substring(with: r).hasSuffix("*/") || r.length < 4 { state.comment = "*/" }
            } else if match.range(at: 3).location != NSNotFound {
                // A JSON string followed by a colon is a key.
                var next = NSMaxRange(r)
                while next < end, text.character(at: next) == 32 { next += 1 }
                out.append((r, script == .json && next < end && text.character(at: next) == 58 ? .attribute : .string))
            }
            else if match.range(at: 4).location != NSNotFound {
                out.append((r, .string))
                let body = text.substring(with: r)
                if body.count == 1 || !body.hasSuffix("`") || body.hasSuffix("\\`") { state.quote = "`" }
            } else if match.range(at: 5).location != NSNotFound { out.append((r, .string)) }
            else if match.range(at: 6).location != NSNotFound { out.append((r, .type)) }
            else if match.range(at: 7).location != NSNotFound { out.append((r, .number)) }
            else if match.range(at: 8).location != NSNotFound { out.append((r, .variable)) }
            else if match.range(at: 10).location != NSNotFound { out.append((r, .attribute)) }
            else if match.range(at: 11).location != NSNotFound { out.append((r, .number)) }
            else if match.range(at: 9).location != NSNotFound {
                let word = text.substring(with: r)
                if script == .css { if word.hasPrefix("@") { out.append((r, .keyword)) }; continue }
                // The name after fn or function is the function being declared, generic or not.
                if afterDeclaration { afterDeclaration = false; out.append((r, .function)); continue }
                if words.contains(word) { out.append((r, .keyword)); afterDeclaration = word == "fn" || word == "function"; continue }
                var next = NSMaxRange(r)
                while next < end, text.character(at: next) == 32 { next += 1 }
                let follow = next < end ? text.character(at: next) : 0
                if follow == 40 || (script == .rust && follow == 33) { out.append((r, .function)) } // ( or macro!
                else if let first = word.unicodeScalars.first, CharacterSet.uppercaseLetters.contains(first) {
                    out.append((r, .type))
                }
            }
        }
    }

    // MARK: Markup

    /// HTML, and Vue single-file components, whose `<script>` and `<style>` are colored as code.
    static func markup(_ text: NSString, _ range: NSRange, script: Script, vue: Bool,
                       _ state: inout HighlightState, _ out: inout [Token]) {
        var i = range.location
        let end = NSMaxRange(range)
        if state.section == .unknown {
            let trimmed = text.substring(with: range).trimmingCharacters(in: .whitespaces)
            state.section = vue && !trimmed.hasPrefix("<") && !trimmed.isEmpty ? .script : .markup
        }
        func find(_ needle: String, from: Int) -> Int? {
            let r = text.range(of: needle, options: .caseInsensitive, range: NSRange(location: from, length: end - from))
            return r.location == NSNotFound ? nil : r.location
        }
        while i < end {
            if state.section == .script || state.section == .style {
                let closer = state.section == .style ? "</style" : "</script"
                let stop = find(closer, from: i) ?? end
                code(text, NSRange(location: i, length: stop - i), state.section == .style ? .css : script, &state, &out)
                guard stop < end else { return }
                state.section = .markup; state.comment = nil; state.quote = nil
                i = stop; continue
            }
            if let close = state.comment {
                let found = find(close, from: i)
                let stop = found.map { $0 + (close as NSString).length } ?? end
                out.append((NSRange(location: i, length: stop - i), .comment))
                guard found != nil else { return }
                state.comment = nil; i = stop; continue
            }
            if state.inTag { i = attributes(text, from: i, end: end, &state, &out); continue }
            // Text between tags: look for the next tag, comment or interpolation.
            var next = i
            while next < end, text.character(at: next) != 60, text.character(at: next) != 123 { next += 1 } // < {
            guard next < end else { return }
            let rest = text.substring(with: NSRange(location: next, length: min(4, end - next)))
            if rest.hasPrefix("<!--") { state.comment = "-->"; i = next; continue }
            if rest.hasPrefix("{{") {
                out.append((NSRange(location: next, length: 2), .punctuation))
                let stop = find("}}", from: next + 2) ?? end
                var inside = HighlightState()
                code(text, NSRange(location: next + 2, length: stop - next - 2), script, &inside, &out)
                if stop < end { out.append((NSRange(location: stop, length: 2), .punctuation)) }
                i = min(end, stop + 2); continue
            }
            if text.character(at: next) == 60, next + 1 < end,
               let s = Unicode.Scalar(text.character(at: next + 1)), CharacterSet.letters.contains(s) || s == "/" {
                var j = next + 1
                let closing = text.character(at: j) == 47
                if closing { j += 1 }
                let nameStart = j
                while j < end, let s = Unicode.Scalar(text.character(at: j)),
                      CharacterSet.alphanumerics.contains(s) || s == "-" || s == ":" || s == "." { j += 1 }
                out.append((NSRange(location: next, length: j - next), .tag))
                let name = text.substring(with: NSRange(location: nameStart, length: j - nameStart)).lowercased()
                state.inTag = true
                i = attributes(text, from: j, end: end, &state, &out)
                if !state.inTag && !closing {
                    if name == "script" { state.section = .script } else if name == "style" { state.section = .style }
                }
                continue
            }
            i = next + 1
        }
    }

    /// Attribute names and values inside a tag, until `>`. Returns where it stopped.
    private static func attributes(_ text: NSString, from start: Int, end: Int,
                                   _ state: inout HighlightState, _ out: inout [Token]) -> Int {
        var i = start
        while i < end {
            let c = text.character(at: i)
            if c == 62 { out.append((NSRange(location: i, length: 1), .tag)); state.inTag = false; return i + 1 } // >
            if c == 47, i + 1 < end, text.character(at: i + 1) == 62 {
                out.append((NSRange(location: i, length: 2), .tag)); state.inTag = false; return i + 2
            }
            if c == 34 || c == 39 {
                var j = i + 1
                while j < end && text.character(at: j) != c { j += 1 }
                out.append((NSRange(location: i, length: min(end, j + 1) - i), .string))
                i = min(end, j + 1); continue
            }
            if let s = Unicode.Scalar(c), CharacterSet.letters.contains(s) || s == ":" || s == "@" || s == "#" || s == "_" {
                var j = i + 1
                while j < end, let t = Unicode.Scalar(text.character(at: j)),
                      CharacterSet.alphanumerics.contains(t) || "-:._@#".unicodeScalars.contains(t) { j += 1 }
                out.append((NSRange(location: i, length: j - i), .attribute))
                i = j; continue
            }
            i += 1
        }
        return end
    }
}
