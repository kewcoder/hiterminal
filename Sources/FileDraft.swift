import Foundation
import Darwin


final class FileDraft {
    let url: URL
    private(set) var baseline: Data?
    private(set) var original = ""
    var text = ""
    var dirty: Bool { text != original }
    var conflicted = false

    let root: URL
    let relativePath: String

    init(folder: URL, path: String) throws {
        root = folder.standardizedFileURL.resolvingSymlinksInPath()
        relativePath = path
        let parts = path.components(separatedBy: "/")
        guard !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else {
            throw WorkspaceError("Choose a file inside this worktree.")
        }
        url = root.appendingPathComponent(path)
        try validateLocation()
        try reload()
    }

    private func validateLocation() throws {
        let parent = url.deletingLastPathComponent()
        let resolved = parent.resolvingSymlinksInPath().standardizedFileURL.path
        guard resolved == parent.standardizedFileURL.path &&
              (resolved == root.path || resolved.hasPrefix(root.path + "/")) else {
            throw WorkspaceError("This path crosses a symbolic link. Open the original file inside its worktree.")
        }
    }

    func disk() throws -> Data? { try validateLocation(); return try Self.snapshot(url) }

    static func snapshot(_ path: URL) throws -> Data? {
        var info = stat()
        if lstat(path.path, &info) != 0 {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard info.st_mode & S_IFMT == S_IFREG else { throw WorkspaceError("Symbolic links and special files are read-only.") }
        let fd = open(path.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw WorkspaceError("Cannot open \(path.lastPathComponent) for reading.") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size < 8 * 1024 * 1024 else {
            throw WorkspaceError("Files larger than 8 MB cannot be opened in the text editor.")
        }
        return try handle.readToEnd() ?? Data()
    }

    static func decoded(_ data: Data?) throws -> String {
        guard var raw = data else { return "" }
        if raw.starts(with: [0xef, 0xbb, 0xbf]) { raw.removeFirst(3) }
        guard let value = String(data: raw, encoding: .utf8), !value.utf8.contains(0) else {
            throw WorkspaceError("Binary or non-UTF-8 file · Text editing unavailable.")
        }
        return value
    }

    func reload() throws {
        let latest = try disk()
        let value = try Self.decoded(latest)
        baseline = latest; original = value; text = value; conflicted = false
    }

    // Cocoa inserts LF for Return. Keep the file's style for newly entered lines.
    var insertionNewline: String {
        if original.contains("\r\n") { return "\r\n" }
        return original.contains("\r") && !original.contains("\n") ? "\r" : "\n"
    }

    private func confirmBaseline() throws {
        if try disk() != baseline {
            conflicted = true
            throw WorkspaceError("The file changed on disk. Your draft is still open.")
        }
    }

    func save() throws {
        try confirmBaseline()
        guard dirty || baseline == nil else { return }
        var data = Data()
        if baseline?.starts(with: [0xef, 0xbb, 0xbf]) == true { data.append(contentsOf: [0xef, 0xbb, 0xbf]) }
        data.append(contentsOf: text.utf8)
        let folder = url.deletingLastPathComponent()
        var template = Array(folder.appendingPathComponent(".claude-workspace.XXXXXX").path.utf8CString)
        let fd = mkstemp(&template)
        guard fd >= 0 else { throw WorkspaceError("Cannot create a temporary file in this directory.") }
        let temp = String(cString: template)
        defer { unlink(temp); close(fd) }
        let writer = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        try writer.write(contentsOf: data)
        var info = stat()
        if baseline != nil {
            guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
                try confirmBaseline(); throw WorkspaceError("Cannot read the original permissions.")
            }
            guard fchmod(fd, info.st_mode & 0o7777) == 0 else { throw WorkspaceError("Cannot preserve file permissions.") }
        }
        try writer.synchronize()
        try confirmBaseline()
        let result = baseline == nil ? link(temp, url.path) : rename(temp, url.path)
        if result != 0 {
            try confirmBaseline()
            throw WorkspaceError("Cannot save \(url.lastPathComponent).")
        }
        baseline = data; original = text; conflicted = false
    }
}
