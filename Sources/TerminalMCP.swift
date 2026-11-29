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
    /// list_terminals: claude, shell, command (from run_in_terminal) or process (the environment's).
    var kind: String? = nil
}

struct TerminalRequest: Codable {
    let action: String
    let directory: String
    var command: String?
    var title: String?
    var id: UUID?
    var tailLines: Int?
    var name: String?
    /// Acts on this task's worktree in the named repository instead of the caller's folder.
    var repo: String?
    /// create_workspace: the branch or commit to start from, and whether to switch the window to it.
    var base: String?
    var open: Bool?
}

/// A repository in Projects, and this task's worktree in it, as Claude Code sees it through MCP.
struct RepositoryRecord: Codable, Equatable {
    let name: String
    let path: String
    var worktree: String?
    var branch: String?
    var role: String?
    var created: Bool?
    var basedOn: String?
    var access: String?
}

/// A worktree's environment as Claude Code sees it through MCP.
struct EnvironmentStatus: Codable, Equatable {
    struct Process: Codable, Equatable {
        let name: String
        let state: String
        let port: Int?
        let url: String?
        let healthy: Bool?
    }
    let worktree: String
    let domain: String?
    let sites: [String]
    let proxies: [String]
    let processes: [Process]
}

struct TerminalResponse: Codable {
    var terminals: [TerminalRecord]?
    var environment: EnvironmentStatus?
    var repositories: [RepositoryRecord]?
    var text: String?
    var error: String?
}

enum TerminalMCP {
    private static let versions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]

    private static let repo: [String: Any] = [
        "type": "string", "minLength": 1, "maxLength": 1024,
        "description": "Act on this task's worktree in another repository, by name or path from list_projects. Omit for this worktree."]

    private static let tools: [[String: Any]] = [
        tool("run_in_terminal", "Run a shell command in a new visible Hiterminal tab in this worktree. Returns immediately with a terminal ID.",
             properties: ["command": ["type": "string", "minLength": 1, "maxLength": 8000],
                          "title": ["type": "string", "maxLength": 80], "repo": repo], required: ["command"]),
        tool("list_terminals", "List this worktree's terminal tabs with their kind (claude, shell, command from run_in_terminal, or process from the environment), status and exit code. read_terminal reads the output of command and process terminals.",
             properties: ["repo": repo]),
        tool("read_terminal", "Read the recent output and status of a command terminal in this worktree.",
             properties: ["terminal_id": ["type": "string", "format": "uuid"],
                          "tail_lines": ["type": "integer", "minimum": 1, "maximum": 500, "default": 80], "repo": repo],
             required: ["terminal_id"]),
        tool("close_terminal", "Close a command terminal that run_in_terminal opened in this worktree, stopping its command if it still runs. Returns its last status and output. Claude Code tabs and the worktree's environment processes cannot be closed this way.",
             properties: ["terminal_id": ["type": "string", "format": "uuid"], "repo": repo], required: ["terminal_id"]),
        tool("environment_status", "Show this worktree's local environment: its domain, Yerd sites and proxies, and each process with its state, port, URL and health.",
             properties: ["repo": repo]),
        tool("read_process_log", "Read the recent output of one of this worktree's processes, such as a queue worker or dev server.",
             properties: ["name": ["type": "string", "minLength": 1, "maxLength": 80],
                          "tail_lines": ["type": "integer", "minimum": 1, "maximum": 500, "default": 80], "repo": repo],
             required: ["name"]),
        tool("restart_process", "Restart one of this worktree's processes.",
             properties: ["name": ["type": "string", "minLength": 1, "maxLength": 80], "repo": repo], required: ["name"]),
        tool("list_projects", "List the repositories in Hiterminal's Projects, and this task's worktree in each one that has it."),
        tool("create_task_worktree", "Before changing another repository, give this task its own worktree there: <repo>-worktrees/<task> on a branch named after this task, from the repository's default branch. Edit files in the returned worktree, never in the repository's main checkout or another task's worktree. Reuses the worktree when this task already has one.",
             properties: ["repo": ["type": "string", "minLength": 1, "maxLength": 1024,
                                   "description": "The repository's name or path from list_projects."]],
             required: ["repo"]),
        tool("create_workspace", "Start a separate task in a new Hiterminal workspace, like New Workspace… in the app: a branch and worktree named after the task in <repo>-worktrees/<name>, listed in Projects with its own Claude Code tab and, when the repository has .yerd.toml files, its own environment. Use it when asked to start new work alongside this task. For changes this task needs in another repository, use create_task_worktree instead.",
             properties: ["name": ["type": "string", "minLength": 1, "maxLength": 100,
                                   "description": "The task, such as Fix refund rounding, or an existing branch such as feature/refunds. A new branch and the folder are named after it; an existing branch, local or on origin, becomes the workspace, and a worktree that already has it is reused."],
                          "repo": ["type": "string", "minLength": 1, "maxLength": 1024,
                                   "description": "The repository's name or path from list_projects. Omit for this worktree's repository."],
                          "base": ["type": "string", "minLength": 1, "maxLength": 255,
                                   "description": "The branch or commit to start from, such as origin/main. Omit for the main checkout's current branch."],
                          "open": ["type": "boolean", "default": false,
                                   "description": "Switch Hiterminal's window to the new workspace."]],
             required: ["name"])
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
                      "instructions": "Use run_in_terminal for dev servers, watch tasks, and commands requested in a visible terminal, and close_terminal when one is no longer needed. Use environment_status to find this worktree's URLs and processes, and read_process_log when a page or job fails. When the task needs changes in another repository, call create_task_worktree first and edit only the worktree it returns; pass repo to the other tools to act there. To start a separate task in its own workspace and Claude Code tab, call create_workspace."]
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
            if let repo = args["repo"] {
                guard let text = repo as? String, !text.trimmingCharacters(in: .whitespaces).isEmpty, text.count <= 1024 else {
                    throw WorkspaceError("repo must be a repository name or path from list_projects.")
                }
                request.repo = text
            }
            switch name {
            case "run_in_terminal":
                request.command = args["command"] as? String
                request.title = args["title"] as? String
                try validateCommand(request.command, title: request.title)
            case "list_terminals":
                break
            case "close_terminal":
                guard let value = args["terminal_id"] as? String, let id = UUID(uuidString: value) else {
                    throw WorkspaceError("Provide a valid terminal_id from run_in_terminal or list_terminals.")
                }
                request.id = id
            case "read_terminal":
                guard let value = args["terminal_id"] as? String, let id = UUID(uuidString: value) else {
                    throw WorkspaceError("Provide a valid terminal_id from run_in_terminal or list_terminals.")
                }
                let lines = args["tail_lines"] as? Int ?? 80
                guard (1...500).contains(lines) else { throw WorkspaceError("tail_lines must be between 1 and 500.") }
                request.id = id
                request.tailLines = lines
            case "environment_status", "list_projects":
                break
            case "create_task_worktree":
                guard request.repo != nil else { throw WorkspaceError("Provide the repository's name or path from list_projects.") }
            case "create_workspace":
                guard let task = (args["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !task.isEmpty,
                      task.count <= 100, !task.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                      task.unicodeScalars.contains(where: { $0.isASCII && CharacterSet.alphanumerics.contains($0) }) else {
                    throw WorkspaceError("Provide the task name, up to 100 characters with letters or digits.")
                }
                request.name = task
                if let base = args["base"] {
                    guard let text = base as? String, !text.isEmpty, text.count <= 255 else {
                        throw WorkspaceError("base must be a branch or commit name.")
                    }
                    request.base = text
                }
                if let open = args["open"] {
                    guard let flag = open as? Bool else { throw WorkspaceError("open must be true or false.") }
                    request.open = flag
                }
            case "read_process_log", "restart_process":
                guard let process = args["name"] as? String, !process.isEmpty, process.count <= 80 else {
                    throw WorkspaceError("Provide the process name from environment_status.")
                }
                request.name = process
                if name == "read_process_log" {
                    let lines = args["tail_lines"] as? Int ?? 80
                    guard (1...500).contains(lines) else { throw WorkspaceError("tail_lines must be between 1 and 500.") }
                    request.tailLines = lines
                }
            default:
                throw WorkspaceError("Unknown tool: " + name)
            }
            // Creating a worktree checks out the repository, which can take a while in a large one.
            let response = try TerminalIPC.request(request, timeout: ["create_task_worktree", "create_workspace"].contains(name) ? 180 : 8)
            if let error = response.error { throw WorkspaceError(error) }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            if let text = response.text { return ["content": [["type": "text", "text": text]]] }
            if let repositories = response.repositories {
                let data = try encoder.encode(repositories)
                return ["content": [["type": "text", "text": String(decoding: data, as: UTF8.self)]]]
            }
            if let environment = response.environment {
                let data = try encoder.encode(environment)
                return ["content": [["type": "text", "text": String(decoding: data, as: UTF8.self)]]]
            }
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
