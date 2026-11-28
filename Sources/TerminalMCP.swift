import Foundation

struct TerminalRecord: Codable {
    let id: UUID
    let title: String
    let command: String
    let worktree: String
    let status: String
    let exitCode: Int32?
    let output: String?
    let truncated: Bool?
}

struct TerminalRequest: Codable {
    let action: String
    let directory: String
    var command: String?
    var title: String?
    var id: UUID?
    var tailLines: Int?
}

struct TerminalResponse: Codable {
    var terminals: [TerminalRecord]?
    var error: String?
}

enum TerminalMCP {
    private static let versions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]

    private static let tools: [[String: Any]] = [
        tool("run_in_terminal", "Run a shell command in a new visible Hiterminal tab in this worktree. Returns immediately with a terminal ID.",
             properties: ["command": ["type": "string", "minLength": 1, "maxLength": 8000],
                          "title": ["type": "string", "maxLength": 80]], required: ["command"]),
        tool("list_terminals", "List commands launched through MCP in this worktree, including their status and exit code."),
        tool("read_terminal", "Read the recent output and status of a command terminal in this worktree.",
             properties: ["terminal_id": ["type": "string", "format": "uuid"],
                          "tail_lines": ["type": "integer", "minimum": 1, "maximum": 500, "default": 80]],
             required: ["terminal_id"])
    ]

    private static func tool(_ name: String, _ description: String, properties: [String: Any] = [:],
                             required: [String] = []) -> [String: Any] {
        ["name": name, "description": description,
         "inputSchema": ["type": "object", "properties": properties, "required": required, "additionalProperties": false]]
    }

    static func serve() {
        while let line = readLine() {
            do {
                guard let message = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else {
                    sendError(-32600, "Invalid request", id: NSNull()); continue
                }
                handle(message)
            } catch {
                sendError(-32700, "Invalid JSON", id: NSNull())
            }
        }
    }

    private static func handle(_ message: [String: Any]) {
        guard let id = message["id"] else { return }
        guard message["jsonrpc"] as? String == "2.0", let method = message["method"] as? String else {
            sendError(-32600, "Invalid request", id: id); return
        }
        let params = message["params"] as? [String: Any] ?? [:]
        let result: [String: Any]
        switch method {
        case "initialize":
            let requested = params["protocolVersion"] as? String ?? ""
            result = ["protocolVersion": versions.contains(requested) ? requested : versions[0],
                      "serverInfo": ["name": "hiterminal", "version": "0.1.0"],
                      "capabilities": ["tools": [String: Any]()],
                      "instructions": "Use run_in_terminal for dev servers, watch tasks, and commands requested in a visible terminal."]
        case "ping":
            result = [:]
        case "tools/list":
            result = ["tools": tools]
        case "tools/call":
            result = call(params)
        default:
            sendError(-32601, "Method not found", id: id); return
        }
        send(["jsonrpc": "2.0", "id": id, "result": result])
    }

    private static func call(_ params: [String: Any]) -> [String: Any] {
        do {
            let name = params["name"] as? String ?? ""
            let args = params["arguments"] as? [String: Any] ?? [:]
            var request = TerminalRequest(action: name, directory: FileManager.default.currentDirectoryPath)
            switch name {
            case "run_in_terminal":
                request.command = args["command"] as? String
                request.title = args["title"] as? String
                try validateCommand(request.command, title: request.title)
            case "list_terminals":
                break
            case "read_terminal":
                guard let value = args["terminal_id"] as? String, let id = UUID(uuidString: value) else {
                    throw WorkspaceError("Provide a valid terminal_id from run_in_terminal or list_terminals.")
                }
                let lines = args["tail_lines"] as? Int ?? 80
                guard (1...500).contains(lines) else { throw WorkspaceError("tail_lines must be between 1 and 500.") }
                request.id = id
                request.tailLines = lines
            default:
                throw WorkspaceError("Unknown tool: " + name)
            }
            let response = try TerminalIPC.request(request)
            if let error = response.error { throw WorkspaceError(error) }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let terminals = response.terminals ?? []
            let data = try encoder.encode(terminals)
            return ["content": [["type": "text", "text": String(decoding: data, as: UTF8.self)]]]
        } catch {
            return ["isError": true, "content": [["type": "text", "text": error.localizedDescription]]]
        }
    }

    static func validateCommand(_ command: String?, title: String?) throws {
        guard let command, !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              command.utf8.count <= 8000, !command.utf8.contains(0) else {
            throw WorkspaceError("Provide a nonempty command of at most 8,000 UTF-8 bytes.")
        }
        if let title, title.count > 80 || title.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) {
            throw WorkspaceError("The terminal title must have at most 80 printable characters.")
        }
    }

    private static func sendError(_ code: Int, _ message: String, id: Any) {
        send(["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]])
    }

    private static func send(_ message: [String: Any]) {
        guard var data = try? JSONSerialization.data(withJSONObject: message) else { return }
        data.append(10)
        FileHandle.standardOutput.write(data)
    }
}
