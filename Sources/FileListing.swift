import Foundation

final class FileNode: NSObject {
    let url: URL, path: String
    let folder: Bool, link: Bool
    var children: [FileNode]?
    init(_ url: URL, path: String, folder: Bool, link: Bool) {
        self.url = url; self.path = path; self.folder = folder; self.link = link
    }
}

enum FileListing {
    static func children(_ node: FileNode) throws -> [FileNode] {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
        let urls = try FileManager.default.contentsOfDirectory(at: node.url, includingPropertiesForKeys: Array(keys))
        return urls.map { url in
            let attributes = try? url.resourceValues(forKeys: keys)
            let link = attributes?.isSymbolicLink == true
            let name = url.lastPathComponent
            return FileNode(url, path: node.path.isEmpty ? name : node.path + "/" + name,
                            folder: attributes?.isDirectory == true && !link, link: link)
        }.sorted { a, b in
            if a.folder != b.folder { return a.folder }
            return a.url.lastPathComponent.localizedStandardCompare(b.url.lastPathComponent) == .orderedAscending
        }
    }

    static func search(root: URL, query: String, update: ([FileNode]) -> Void = { _ in }, cancelled: () -> Bool) -> [FileNode] {
        let heavy: Set<String> = [".git", "node_modules", ".build", "vendor", "DerivedData", "build"]
        var pending = [FileNode(root, path: "", folder: true, link: false)], deferred: [FileNode] = []
        var found: [FileNode] = []
        var nextUpdate = ContinuousClock.now
        var hasUnreportedMatches = false
        while !pending.isEmpty || !deferred.isEmpty {
            if cancelled() { return [] }
            if pending.isEmpty { pending = deferred; deferred.removeAll() }
            let directory = pending.removeLast()
            guard let items = try? children(directory) else { continue }
            var folders: [FileNode] = []
            for item in items {
                if cancelled() { return [] }
                if !item.folder && item.path.localizedCaseInsensitiveContains(query) {
                    found.append(item)
                    hasUnreportedMatches = true
                    if found.count == 200 { return found }
                }
                if item.folder {
                    if heavy.contains(item.url.lastPathComponent) { deferred.append(item) }
                    else { folders.append(item) }
                }
            }
            if hasUnreportedMatches, ContinuousClock.now >= nextUpdate {
                update(found)
                nextUpdate = ContinuousClock.now.advanced(by: .milliseconds(100))
                hasUnreportedMatches = false
            }
            pending.append(contentsOf: folders.reversed())
        }
        return found
    }
}
