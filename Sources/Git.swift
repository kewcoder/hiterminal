import Foundation

struct WorkspaceError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct Patch {
    var name: String
    var status: String
    var text: String
}

struct GitRepository {
    let root: URL
    let watchPaths: [String]

    struct Output {
        let data: Data
        let status: Int32
        var string: String { String(decoding: data, as: UTF8.self) }
        var line: String { string.hasSuffix("\n") ? String(string.dropLast()) : string }
    }

    static func call(_ cwd: URL, _ arguments: [String], allowed: [Int32] = [0],
                     limit: Int = 16 * 1024 * 1024) throws -> Output {
        let task = Process(), stdout = Pipe(), stderr = Pipe()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        task.arguments = ["--no-pager", "-c", "color.ui=false", "-C", cwd.path] + arguments
        var env = ProcessInfo.processInfo.environment
        for name in env.keys where name.hasPrefix("GIT_") { env.removeValue(forKey: name) }
        env["GIT_OPTIONAL_LOCKS"] = "0"
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["LC_ALL"] = "C"
        task.environment = env
        task.standardOutput = stdout; task.standardError = stderr
        task.standardInput = FileHandle.nullDevice
        try task.run()
        let err = DispatchGroup()
        final class Diagnostic: @unchecked Sendable { var bytes = Data() }
        let diagnostic = Diagnostic()
        err.enter()
        DispatchQueue.global().async {
            while true {
                let chunk = stderr.fileHandleForReading.availableData
                if chunk.isEmpty { break }
                diagnostic.bytes.append(chunk.prefix(max(0, 4096 - diagnostic.bytes.count)))
            }
            err.leave()
        }
        var bytes = Data(), overflow = false
        while true {
            let chunk = stdout.fileHandleForReading.availableData
            if chunk.isEmpty { break }
            let remaining = max(0, limit - bytes.count)
            overflow = overflow || chunk.count > remaining
            bytes.append(chunk.prefix(remaining))
        }
        task.waitUntilExit(); err.wait()
        guard allowed.contains(task.terminationStatus) else {
            let detail = String(decoding: diagnostic.bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw WorkspaceError(detail.isEmpty ? "Git exited with status \(task.terminationStatus)." : detail)
        }
        guard !overflow else { throw WorkspaceError("This Git result exceeds the \(limit / 1024 / 1024) MB preview limit.") }
        return Output(data: bytes, status: task.terminationStatus)
    }

    init(folder: URL) throws {
        let path = try Self.call(folder, ["rev-parse", "--show-toplevel"]).line
        root = URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath().standardizedFileURL
        let dirs = try ["--git-dir", "--git-common-dir"].map {
            try Self.call(folder, ["rev-parse", "--path-format=absolute", $0]).line
        }
        watchPaths = Array(Set([root.path] + dirs))
    }

    func branch() -> String {
        (try? Self.call(root, ["symbolic-ref", "--short", "HEAD"]).line)
            ?? (try? Self.call(root, ["rev-parse", "--short", "HEAD"]).line) ?? "No commits"
    }

    func workingChanges() throws -> [Patch] {
        let opts = ["--no-ext-diff", "--no-textconv", "--no-color", "--submodule=short", "--find-renames"]
        let head = try Self.call(root, ["rev-parse", "--verify", "--quiet", "HEAD"], allowed: [0, 1])
        let revision = head.status == 0 ? head.line : try Self.call(root, ["hash-object", "-t", "tree", "/dev/null"]).line
        let output = try Self.call(root, ["diff", "--raw", "-z", "--patch"] + opts + [revision, "--"]).data
        var result: [Patch] = []
        if let separator = output.range(of: Data([0, 0])) {
            let fields = output[..<separator.lowerBound].split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
            var metadata: [(String, String)] = [], i = 0
            while i + 1 < fields.count {
                let code = fields[i].split(separator: " ").last.map(String.init) ?? "M"
                var name = fields[i + 1]; i += 2
                if (code.hasPrefix("R") || code.hasPrefix("C")) && i < fields.count {
                    name += " → " + fields[i]; i += 1
                }
                metadata.append((name, String(code.prefix(1))))
            }
            let patch = String(decoding: output[separator.upperBound...], as: UTF8.self)
            let headers = try NSRegularExpression(pattern: #"(?m)^diff --(?:git|cc|combined) "#)
            let ns = patch as NSString
            let starts = headers.matches(in: patch, range: NSRange(location: 0, length: ns.length)).map(\.range.location)
            if starts.count == metadata.count {
                for i in starts.indices {
                    let end = i + 1 < starts.count ? starts[i + 1] : ns.length
                    result.append(Patch(name: metadata[i].0, status: metadata[i].1,
                                        text: ns.substring(with: NSRange(location: starts[i], length: end - starts[i]))))
                }
            } else if !patch.isEmpty {
                result.append(Patch(name: "Combined patch", status: "M", text: patch))
            }
        }
        let files = try Self.call(root, ["ls-files", "-z", "--others", "--exclude-standard"]).data
        var budget = max(0, 16 * 1024 * 1024 - output.count)
        for raw in files.split(separator: 0) {
            guard let name = String(data: Data(raw), encoding: .utf8) else {
                result.append(Patch(name: "Non-UTF-8 path", status: "?", text: "Path cannot be displayed.")); continue
            }
            let file = root.appendingPathComponent(name)
            let attrs = try? FileManager.default.attributesOfItem(atPath: file.path)
            var patch = "File contents unavailable."
            let type = attrs?[.type] as? FileAttributeType
            if type == .typeRegular || type == .typeSymbolicLink {
                if let size = attrs?[.size] as? Int, size <= min(2 * 1024 * 1024, budget), budget > 0 {
                    let data = try Self.call(root, ["diff", "--no-index"] + opts + ["--", "/dev/null", name], allowed: [0, 1])
                    patch = data.string; budget -= data.data.count
                } else { patch = "New file exceeds the preview limit." }
            }
            result.append(Patch(name: name, status: "?", text: patch))
        }
        return result
    }
}
