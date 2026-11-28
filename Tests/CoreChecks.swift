import Foundation
import Darwin

@main struct CoreChecks {
    static var checks = 0
    static func check(_ description: String, _ condition: @autoclosure () throws -> Bool) throws {
        if try !condition() { throw WorkspaceError("FAILED: " + description) }
        checks += 1; print("PASS", description)
    }
    static func main() throws {
        let fm = FileManager.default
        let temp = fm.temporaryDirectory.appendingPathComponent("cw-check-\(UUID())", isDirectory: true)
        try fm.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: temp) }
        let root = temp.appendingPathComponent("project with spaces", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        @discardableResult func git(_ args: String...) throws -> String {
            try GitRepository.call(root, ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                                          "-c", "core.hooksPath=/dev/null", "-c", "commit.gpgSign=false"] + args).line
        }
        func write(_ name: String, _ text: String) throws { try Data(text.utf8).write(to: root.appendingPathComponent(name)) }
        try git("init", "-b", "main")
        let repo = try GitRepository(folder: root)
        try check("Unborn worktree is clean", try repo.workingChanges().isEmpty)
        try write("renamed-before.txt", "rename me\n"); try write("delete.txt", "delete me\n")
        try write("edit.txt", "original\n"); try write(".gitignore", ".env*\nignored*\n")
        try git("add", ".")
        try check("Staged files before first commit", try repo.workingChanges().count == 4)
        try git("commit", "-qm", "base")
        try git("switch", "-c", "stack/parent")
        try write("parent.txt", "parent change\n"); try git("add", "."); try git("commit", "-qm", "parent")
        try git("switch", "-c", "stack/child")
        try write("child.txt", "child change\n"); try git("add", "."); try git("commit", "-qm", "child")
        let second = temp.appendingPathComponent("other worktree")
        try git("worktree", "add", "-q", second.path, "main")
        let repo2 = try GitRepository(folder: second)
        try check("Worktree roots are distinct", repo.root != repo2.root)
        try check("Each worktree has its own branch", repo.branch() == "stack/child" && repo2.branch() == "main")
        try check("Linked worktrees watch common refs", !Set(repo.watchPaths).intersection(repo2.watchPaths).isEmpty)
        try git("mv", "renamed-before.txt", "new name.txt"); try fm.removeItem(at: root.appendingPathComponent("delete.txt"))
        try write("edit.txt", "staged line\n"); try git("add", "edit.txt"); try write("edit.txt", "staged line\nunstaged line\n")
        try write("untracked\nname.txt", "new file content\n"); try write("ignored-local", "ignored\n")
        let working = try repo.workingChanges()
        try check("Renames are labelled", working.contains { $0.status == "R" && $0.name.contains("→ new name.txt") })
        try check("Deletes are shown", working.contains { $0.name == "delete.txt" && $0.status == "D" })
        try check("Staged and unstaged changes are combined", working.contains { $0.name == "edit.txt" && $0.text.contains("+staged line\n+unstaged line") })
        try check("Untracked paths can contain newlines", working.contains { $0.name == "untracked\nname.txt" && $0.text.contains("+new file content") })
        try check("Ignored paths are excluded", !working.contains { $0.name == "ignored-local" })
        try check("Committed branch changes are excluded", !working.contains { ["parent.txt", "child.txt"].contains($0.name) })
        try check("Second worktree stays clean", try repo2.workingChanges().isEmpty)
        let envURL = root.appendingPathComponent(".env")
        let raw = Data([0xef, 0xbb, 0xbf]) + Data("# comment\r\nAPI_KEY=\"old\"\r\nEMPTY=''".utf8)
        try raw.write(to: envURL)
        chmod(envURL.path, 0o640)
        let draft = try FileDraft(folder: root, path: ".env")
        draft.text = draft.text.replacingOccurrences(of: "old", with: "new"); try draft.save()
        try check("BOM, CRLF, quotes, comment and missing final newline survive editing",
                  try Data(contentsOf: envURL) == Data([0xef, 0xbb, 0xbf]) + Data("# comment\r\nAPI_KEY=\"new\"\r\nEMPTY=''".utf8))
        var info = stat(); stat(envURL.path, &info)
        try check("Permission bits survive atomic replacement", info.st_mode & 0o777 == 0o640)
        draft.text = "local"; try write(".env", "external\n")
        do { try draft.save(); throw WorkspaceError("Missing conflict") }
        catch { try check("External change retains draft and disk", draft.conflicted && draft.text == "local" && (try Data(contentsOf: envURL)) == Data("external\n".utf8)) }
        try draft.reload(); try check("Explicit reload clears conflict", draft.text == "external\n" && !draft.conflicted)
        let fresh = try FileDraft(folder: root, path: ".env.local"); fresh.text = "X=1\n"; try fresh.save()
        stat(fresh.url.path, &info)
        try check("New env file is private", info.st_mode & 0o777 == 0o600)
        fresh.text = "X=2\n"; try fm.removeItem(at: fresh.url)
        do { try fresh.save(); throw WorkspaceError("Missing deletion conflict") }
        catch { try check("Deleted env is not silently recreated", fresh.conflicted && !fm.fileExists(atPath: fresh.url.path)) }
        try fm.createSymbolicLink(at: fresh.url, withDestinationURL: envURL)
        var refused = false
        do { _ = try FileDraft(folder: root, path: ".env.local") } catch { refused = true }
        try check("Symlink does not overwrite target", refused)
        let nested = root.appendingPathComponent("services/api/.config")
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        try write("services/api/.config/.env.production", "# nested\nX=1\n")
        let paths = FileListing.search(root: root, query: ".env", cancelled: { false }).map(\.path)
        try check("Search finds ignored files inside nested hidden folders", paths.contains("services/api/.config/.env.production"))
        let nestedDraft = try FileDraft(folder: root, path: "services/api/.config/.env.production")
        nestedDraft.text += "PORT=4000\n"; try nestedDraft.save()
        try check("Nested file edits reach the original path", try String(contentsOf: nestedDraft.url, encoding: .utf8).hasSuffix("PORT=4000\n"))
        let source = try FileDraft(folder: root, path: "child.txt")
        source.text = "edited source\n"; try source.save()
        try check("General project source can be edited", try String(contentsOf: source.url, encoding: .utf8) == "edited source\n")
        try fm.createSymbolicLink(at: root.appendingPathComponent("outside"), withDestinationURL: second)
        var rejected = 0
        for path in ["../outside", "outside/child.txt", "/tmp/example"] {
            do { _ = try FileDraft(folder: root, path: path) } catch { rejected += 1 }
        }
        try check("Editor confines paths to the worktree", rejected == 3)
        try Data([0, 1, 2]).write(to: root.appendingPathComponent("binary.dat"))
        var binaryRefused = false
        do { _ = try FileDraft(folder: root, path: "binary.dat") } catch { binaryRefused = true }
        try check("Binary files are read-only", binaryRefused)

        let config = temp.appendingPathComponent("claude-config", isDirectory: true)
        try check("Claude project folders encode every non-alphanumeric character",
                  ClaudeHistory.encode("/Users/me/my app/hitpay-core_v2") == "-Users-me-my-app-hitpay-core-v2")
        let chats = ClaudeHistory.folder(for: root, config: config)
        try fm.createDirectory(at: chats, withIntermediateDirectories: true)
        func transcript(_ id: String, _ lines: [String], age: TimeInterval) throws {
            let url = chats.appendingPathComponent(id + ".jsonl")
            try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url)
            try fm.setAttributes([.modificationDate: Date().addingTimeInterval(-age)], ofItemAtPath: url.path)
        }
        let renamed = "11111111-1111-4111-8111-111111111111", titled = "22222222-2222-4222-8222-222222222222"
        let prompted = "33333333-3333-4333-8333-333333333333", empty = "44444444-4444-4444-8444-444444444444"
        try transcript(renamed, [#"{"type":"ai-title","aiTitle":"Generated title"}"#,
                                 #"{"type":"custom-title","customTitle":"Renamed chat"}"#], age: 300)
        try transcript(titled, [#"{"type":"user","message":{"role":"user","content":"first prompt"}}"#,
                                #"{"type":"ai-title","aiTitle":"Older title"}"#,
                                #"{"type":"ai-title","aiTitle":"Fix the refund rounding\nsecond line"}"#], age: 60)
        try transcript(prompted, [#"{"type":"user","isMeta":true,"message":{"role":"user","content":"meta"}}"#,
                                  #"{"type":"user","message":{"role":"user","content":"<command-name>/clear</command-name>"}}"#,
                                  #"{"type":"user","message":{"role":"user","content":[{"type":"text","text":"Add a Pay button\nmore"}]}}"#], age: 10)
        try transcript(empty, [#"{"type":"permission-mode","permissionMode":"default"}"#], age: 1)
        try Data("{}\n".utf8).write(to: chats.appendingPathComponent("not-a-session.jsonl"))
        let listed = ClaudeHistory.chats(for: root, config: config)
        try check("Chat history lists conversations newest first and skips empty or foreign files",
                  listed.map(\.id) == [prompted, titled, renamed])
        try check("A /rename title wins over the generated title", listed.last?.title == "Renamed chat")
        try check("The latest generated title is used, first line only", listed[1].title == "Fix the refund rounding")
        try check("Without a title, the first typed prompt names the chat", listed[0].title == "Add a Pay button")
        try check("History honours its limit", ClaudeHistory.chats(for: root, limit: 1, config: config).map(\.id) == [prompted])
        try check("A saved session resumes only when its transcript exists",
                  ClaudeHistory.exists(titled, root: root, config: config)
                  && !ClaudeHistory.exists("55555555-5555-4555-8555-555555555555", root: root, config: config)
                  && !ClaudeHistory.exists("../escape", root: root, config: config))
        let alias = temp.appendingPathComponent("alias")
        try fm.createSymbolicLink(at: alias, withDestinationURL: root)
        try check("A worktree opened through a symlink finds the same history", ClaudeHistory.folder(for: alias, config: config) == chats)
        let saved = [SavedClaudeTab(session: titled, name: "Refunds")]
        try check("Saved Claude tabs round-trip through JSON",
                  try JSONDecoder().decode([SavedClaudeTab].self, from: JSONEncoder().encode(saved)) == saved)
        print("\(checks) core checks passed")
    }
}
