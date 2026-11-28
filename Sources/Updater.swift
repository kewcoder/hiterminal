import Foundation

/// Where the running app was built from. `build.sh` writes both values into the app's Info.plist.
struct BuildInfo: Equatable {
    var sourceRoot: URL?
    var commit: String?

    static var current: BuildInfo {
        let info = Bundle.main.infoDictionary ?? [:]
        return BuildInfo(sourceRoot: (info["HiterminalSourceRoot"] as? String).map { URL(fileURLWithPath: $0, isDirectory: true) },
                         commit: info["HiterminalCommit"] as? String)
    }
}

struct UpdateStatus: Equatable {
    var branch: String
    var upstream: String?
    /// Commits on the upstream branch that the source checkout has not pulled.
    var behind: Int
    /// The source checkout is at another commit than the running app, so a build alone updates it.
    var rebuild: Bool
    /// One line per new commit, newest first.
    var commits: [String]

    var available: Bool { behind > 0 || rebuild }
}

/// Updates Hiterminal from its own source checkout: pull the branch, build, then swap the app and reopen it.
enum Updater {
    static func check(source: URL, appCommit: String?, fetch: Bool = true) throws -> UpdateStatus {
        let repo = try GitRepository(folder: source)
        if fetch { _ = try? GitRepository.call(repo.root, ["fetch", "--quiet"]) }
        let branch = repo.branch()
        let upstream = try? GitRepository.call(repo.root, ["rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{u}"]).line
        let head = try GitRepository.call(repo.root, ["rev-parse", "HEAD"]).line
        let behind = upstream == nil ? 0
            : Int((try? GitRepository.call(repo.root, ["rev-list", "--count", "HEAD..@{u}"]).line) ?? "0") ?? 0
        let known = appCommit.map { commit in
            (try? GitRepository.call(repo.root, ["cat-file", "-e", commit + "^{commit}"])) != nil
        } ?? false
        let rebuild = known && appCommit != head
        let range = behind > 0 ? "HEAD..@{u}" : rebuild ? "\(appCommit!)..HEAD" : nil
        let commits = range.flatMap {
            try? GitRepository.call(repo.root, ["log", "--max-count=20", "--format=%h %s", $0]).string
                .split(separator: "\n").map(String.init)
        } ?? []
        return UpdateStatus(branch: branch, upstream: upstream, behind: behind, rebuild: rebuild, commits: commits)
    }

    /// The shell line that brings the source checkout up to date and builds the app.
    static func buildCommand(source: URL, pull: Bool) -> String {
        "cd " + quote(source.path) + (pull ? " && git pull --ff-only" : "") + " && ./build.sh"
    }

    /// Waits for the running app to quit, puts the new build where the running app lives (moving the old one to
    /// the Trash), and opens it.
    static func installScript(built: URL, target: URL, pid: Int32, trash: URL) -> String {
        let same = built.standardizedFileURL.path == target.standardizedFileURL.path
        var lines = ["#!/bin/bash", "while kill -0 \(pid) 2>/dev/null; do sleep 0.3; done", "set -e"]
        if !same {
            let staging = quote(target.path + ".updating")
            lines += ["rm -rf \(staging)", "/usr/bin/ditto \(quote(built.path)) \(staging)",
                      "if [ -e \(quote(target.path)) ]; then mv \(quote(target.path)) " +
                      "\(quote(trash.path))/\"Hiterminal-previous-$(date +%Y%m%d-%H%M%S).app\"; fi",
                      "mv \(staging) \(quote(target.path))"]
        }
        lines.append("/usr/bin/open \(quote(target.path))")
        return lines.joined(separator: "\n") + "\n"
    }

    static func quote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }
}
