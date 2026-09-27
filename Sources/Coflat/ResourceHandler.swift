import AppKit
import WebKit
import UniformTypeIdentifiers
import DocumentCore

/// Only bundle-relative paths and previously authorized resource tokens are served.
@MainActor
final class ResourceHandler: NSObject, WKURLSchemeHandler {
    let bundleRoot: URL
    private var resources: [String: URL] = [:]
    private var tasks: [ObjectIdentifier: Task<Void, Never>] = [:]

    init(root: URL) { bundleRoot = root.resolvingSymlinksInPath(); super.init() }

    func authorize(_ url: URL) -> String {
        if let token = resources.first(where: { $0.value == url })?.key { return "coflat://app/resource/" + token }
        let token = UUID().uuidString
        resources[token] = url
        return "coflat://app/resource/" + token
    }

    func reset() { resources.removeAll() }

    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        let identifier = ObjectIdentifier(urlSchemeTask)
        guard let url = urlSchemeTask.request.url, url.host == "app" else {
            urlSchemeTask.didFailWithError(DocumentError.inaccessibleResource); return
        }
        let file: URL
        if url.path.hasPrefix("/resource/") {
            guard let resource = resources[url.lastPathComponent] else {
                urlSchemeTask.didFailWithError(DocumentError.inaccessibleResource); return
            }
            file = resource
        } else {
            let path = url.path == "/" ? "index.html" : String(url.path.dropFirst())
            file = bundleRoot.appendingPathComponent(path).standardizedFileURL.resolvingSymlinksInPath()
            guard file.path.hasPrefix(bundleRoot.path + "/") else {
                urlSchemeTask.didFailWithError(DocumentError.inaccessibleResource); return
            }
        }
        let mime = file.pathExtension == "js" ? "text/javascript" :
            (UTType(filenameExtension: file.pathExtension)?.preferredMIMEType ?? "application/octet-stream")
        tasks[identifier] = Task { @MainActor [weak self] in
            do {
                let bytes = try await Task.detached(priority: .userInitiated) { try Data(contentsOf: file) }.value
                guard !Task.isCancelled, self?.tasks[identifier] != nil else { return }
                let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [
                    "Content-Type": mime, "Content-Length": String(bytes.count), "Cache-Control": "no-store"
                ])!
                urlSchemeTask.didReceive(response)
                urlSchemeTask.didReceive(bytes)
                urlSchemeTask.didFinish()
            } catch {
                if !Task.isCancelled { urlSchemeTask.didFailWithError(error) }
            }
            self?.tasks.removeValue(forKey: identifier)
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {
        tasks.removeValue(forKey: ObjectIdentifier(urlSchemeTask))?.cancel()
    }

    func dispose() { tasks.values.forEach { $0.cancel() }; tasks.removeAll(); resources.removeAll() }
}
