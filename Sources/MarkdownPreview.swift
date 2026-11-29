import AppKit
import WebKit
import UniformTypeIdentifiers

/// Shows a rendered Markdown file. Page scripts never run; images next to the file are served from the worktree,
/// links to other worktree files open them in Files, and web links open in the default browser.
final class MarkdownPreview: NSObject, WKNavigationDelegate {
    let view: WKWebView
    var openPath: ((String) -> Void)?
    private var root: URL?
    private var document: URL?
    private var shownPath: String?
    private var restoreScroll: Double?
    private var loading = Set<ObjectIdentifier>()

    override init() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        let proxy = SchemeProxy()
        config.setURLSchemeHandler(proxy, forURLScheme: MarkdownHTML.scheme)
        view = WKWebView(frame: .zero, configuration: config)
        super.init()
        proxy.target = self
        view.navigationDelegate = self
        view.setContentHuggingPriority(.init(1), for: .vertical)
        view.setAccessibilityLabel("Markdown preview")
    }

    /// Renders `text` as the file at `path` inside `root`. Rendering the same file again keeps the scroll position.
    func render(_ text: String, path: String, root: URL) {
        var parts = URLComponents()
        parts.scheme = MarkdownHTML.scheme; parts.host = "worktree"; parts.path = "/" + path
        guard let url = parts.url else { return }
        let again = shownPath == path && self.root == root
        self.root = root; document = url; shownPath = path
        let html = MarkdownHTML.page(text, title: (path as NSString).lastPathComponent)
        guard again else { restoreScroll = nil; view.loadHTMLString(html, baseURL: url); return }
        view.evaluateJavaScript("window.scrollY") { [weak self] value, _ in
            guard let self, self.document == url else { return }
            self.restoreScroll = value as? Double
            self.view.loadHTMLString(html, baseURL: url)
        }
    }

    func clear() {
        shownPath = nil; document = nil; restoreScroll = nil
        view.loadHTMLString("", baseURL: nil)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard let y = restoreScroll else { return }
        restoreScroll = nil
        webView.evaluateJavaScript("window.scrollTo(0, \(y))")
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url else { return decisionHandler(.cancel) }
        var bare = URLComponents(url: url, resolvingAgainstBaseURL: false); bare?.fragment = nil
        let sameDocument = document != nil && bare?.url == document
        if action.navigationType != .linkActivated {
            return decisionHandler(action.targetFrame?.isMainFrame == true && (sameDocument || url.absoluteString == "about:blank")
                                   ? .allow : .cancel)
        }
        if sameDocument && url.fragment != nil { return decisionHandler(.allow) }
        decisionHandler(.cancel)
        switch url.scheme?.lowercased() {
        case "http", "https", "mailto": NSWorkspace.shared.open(url)
        case MarkdownHTML.scheme:
            if let file = resolve(url) { openPath?(file.relative) }
        default: break
        }
    }

    /// A regular file inside the worktree that `url` names, never one reached through `..` or a symbolic link outside it.
    private func resolve(_ url: URL) -> (file: URL, relative: String)? {
        guard let root, url.host == "worktree" else { return nil }
        let relative = String(url.path.drop { $0 == "/" })
        let parts = relative.components(separatedBy: "/")
        guard !relative.isEmpty, !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else { return nil }
        let base = root.resolvingSymlinksInPath().standardizedFileURL.path
        let file = root.appendingPathComponent(relative).resolvingSymlinksInPath().standardizedFileURL
        var isFolder: ObjCBool = false
        guard file.path.hasPrefix(base + "/"), FileManager.default.fileExists(atPath: file.path, isDirectory: &isFolder),
              !isFolder.boolValue else { return nil }
        return (file, relative)
    }

    fileprivate func start(_ task: WKURLSchemeTask) {
        guard let url = task.request.url, let found = resolve(url),
              let type = UTType(filenameExtension: found.file.pathExtension), type.conforms(to: .image) else {
            return task.didFailWithError(URLError(.fileDoesNotExist))
        }
        let id = ObjectIdentifier(task)
        loading.insert(id)
        DispatchQueue.global(qos: .userInitiated).async {
            let size = (try? found.file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            let data = size <= 20 * 1024 * 1024 ? try? Data(contentsOf: found.file) : nil
            DispatchQueue.main.async { [weak self] in
                guard let self, self.loading.remove(id) != nil else { return }
                guard let data else { return task.didFailWithError(URLError(.cannotOpenFile)) }
                task.didReceive(URLResponse(url: url, mimeType: type.preferredMIMEType ?? "application/octet-stream",
                                            expectedContentLength: data.count, textEncodingName: nil))
                task.didReceive(data)
                task.didFinish()
            }
        }
    }

    fileprivate func stop(_ task: WKURLSchemeTask) { loading.remove(ObjectIdentifier(task)) }
}

/// The configuration keeps its scheme handler alive; this avoids a cycle between it and the preview.
private final class SchemeProxy: NSObject, WKURLSchemeHandler {
    weak var target: MarkdownPreview?
    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        if let target { target.start(urlSchemeTask) } else { urlSchemeTask.didFailWithError(URLError(.cancelled)) }
    }
    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) { target?.stop(urlSchemeTask) }
}
