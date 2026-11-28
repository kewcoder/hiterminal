import Darwin
import Foundation

final class TerminalIPC {
    private static let messageLimit = 512 * 1024
    private let queue = DispatchQueue(label: "Hiterminal.terminal.ipc")
    private let source: DispatchSourceRead
    /// Answers a request on the main thread, now or later through the reply closure, for work such as creating a
    /// worktree that should not block the app.
    typealias Handler = (TerminalRequest, GitRepository, @escaping (TerminalResponse) -> Void) -> Void
    private let handle: Handler

    init(handle: @escaping Handler) throws {
        self.handle = handle
        let path = try Self.socketPath()
        let lock = open(path + ".lock", O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard lock >= 0 else { throw WorkspaceError("Could not open the Hiterminal MCP lock.") }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            close(lock)
            throw WorkspaceError("Another Hiterminal instance is already serving MCP.")
        }
        let listener = socket(AF_UNIX, SOCK_STREAM, 0)
        guard listener >= 0 else {
            close(lock)
            throw WorkspaceError("Could not create the Hiterminal MCP socket.")
        }
        do {
            if unlink(path) != 0 && errno != ENOENT { throw WorkspaceError("Could not remove the stale MCP socket.") }
            try Self.withAddress(path) { address, length in
                guard bind(listener, address, length) == 0 else { throw WorkspaceError("Could not bind the MCP socket.") }
            }
            guard chmod(path, 0o600) == 0, listen(listener, 8) == 0,
                  fcntl(listener, F_SETFD, FD_CLOEXEC) == 0,
                  fcntl(listener, F_SETFL, O_NONBLOCK) == 0 else {
                throw WorkspaceError("Could not configure the MCP socket.")
            }
        } catch {
            close(listener); unlink(path); close(lock)
            throw error
        }
        source = DispatchSource.makeReadSource(fileDescriptor: listener, queue: queue)
        source.setEventHandler { [weak self] in self?.acceptRequest(listener) }
        source.setCancelHandler {
            close(listener); unlink(path); close(lock)
        }
        source.resume()
    }

    deinit { source.cancel() }

    private func acceptRequest(_ listener: Int32) {
        let fd = accept(listener, nil, nil)
        guard fd >= 0 else { return }
        var uid: uid_t = 0, gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0, uid == getuid() else { close(fd); return }
        Self.configureConnection(fd)
        let connection = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            let data = try Self.readMessage(connection)
            let request = try JSONDecoder().decode(TerminalRequest.self, from: data)
            let repo = try GitRepository(folder: URL(fileURLWithPath: request.directory, isDirectory: true))
            DispatchQueue.main.async { [handle, queue] in
                handle(request, repo) { response in
                    queue.async {
                        do { try Self.writeMessage(response, to: connection) }
                        catch { try? Self.writeMessage(TerminalResponse(error: error.localizedDescription), to: connection) }
                    }
                }
            }
        } catch {
            try? Self.writeMessage(TerminalResponse(error: error.localizedDescription), to: connection)
        }
    }

    /// Sends a request to the app and waits up to `timeout` seconds for its answer.
    static func request(_ request: TerminalRequest, timeout: Int = 8) throws -> TerminalResponse {
        let path = try socketPath()
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw WorkspaceError("Could not create the MCP connection.") }
        let connection = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        configureConnection(fd, receiveTimeout: timeout)
        try withAddress(path) { address, length in
            guard connect(fd, address, length) == 0 else {
                throw WorkspaceError("Open the current build of Hiterminal, then retry this tool.")
            }
        }
        var uid: uid_t = 0, gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0, uid == getuid() else {
            throw WorkspaceError("The Hiterminal MCP socket belongs to a different user.")
        }
        try writeMessage(request, to: connection)
        return try JSONDecoder().decode(TerminalResponse.self, from: readMessage(connection))
    }

    private static func socketPath() throws -> String {
        var temp = [CChar](repeating: 0, count: Int(PATH_MAX))
        let length = confstr(_CS_DARWIN_USER_TEMP_DIR, &temp, temp.count)
        guard length > 0, length <= temp.count else { throw WorkspaceError("Could not resolve the macOS user temp directory.") }
        return URL(fileURLWithPath: String(cString: temp), isDirectory: true).appendingPathComponent("hit-workspace.sock").path
    }

    private static func withAddress<T>(_ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) throws -> T) throws -> T {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bytes = Array(path.utf8CString)
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            throw WorkspaceError("The MCP socket path is too long.")
        }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes.map { UInt8(bitPattern: $0) }) }
        return try withUnsafePointer(to: &address) {
            try $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                try body($0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }

    private static func configureConnection(_ fd: Int32, receiveTimeout: Int = 8) {
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        _ = fcntl(fd, F_SETFL, 0)
        var receive = timeval(tv_sec: receiveTimeout, tv_usec: 0), send = timeval(tv_sec: 8, tv_usec: 0)
        let size = socklen_t(MemoryLayout<timeval>.size)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &receive, size)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &send, size)
    }

    private static func readMessage(_ handle: FileHandle) throws -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        while data.count < messageLimit {
            let count = Darwin.read(handle.fileDescriptor, &buffer, buffer.count)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { break }
            let end = buffer.prefix(count).firstIndex(of: 10)
            data.append(contentsOf: buffer.prefix(end ?? count))
            if end != nil, data.count <= messageLimit { return data }
        }
        throw WorkspaceError("Hiterminal did not return a complete MCP message.")
    }

    private static func writeMessage<T: Encodable>(_ message: T, to handle: FileHandle) throws {
        var data = try JSONEncoder().encode(message)
        guard data.count <= messageLimit else { throw WorkspaceError("The MCP message exceeded the local size limit.") }
        data.append(10)
        try data.withUnsafeBytes { bytes in
            guard let address = bytes.baseAddress else { return }
            var offset = 0
            while offset < bytes.count {
                let count = send(handle.fileDescriptor, address.advanced(by: offset), bytes.count - offset, MSG_NOSIGNAL)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw WorkspaceError("The Hiterminal MCP connection closed.") }
                offset += count
            }
        }
    }
}
