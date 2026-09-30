import WebKit
import DocumentCore

/// Calls belong to one page lifetime. Replacing that page fails every pending
/// call immediately; late replies and deadlines can never affect its successor.
@MainActor
final class EditorRPC {
    private let webView: WKWebView
    private var invocations: [UUID: CheckedContinuation<Any?, Error>] = [:]
    private var deadlines: [UUID: Task<Void, Never>] = [:]
    private var disposed = false
    var synchronizationTimedOut: (() -> Void)?

    init(webView: WKWebView) { self.webView = webView }

    func call(_ body: String, arguments: [String: Any] = [:], timeout: Double = 15,
              requiresResponsiveEditor: Bool = false) async throws -> Any? {
        guard !disposed else { throw CocoaError(.userCancelled) }
        return try await withCheckedThrowingContinuation { continuation in
            let id = UUID()
            invocations[id] = continuation
            deadlines[id] = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .seconds(timeout)) } catch { return }
                guard let self, let pending = invocations.removeValue(forKey: id) else { return }
                deadlines.removeValue(forKey: id)
                if requiresResponsiveEditor { synchronizationTimedOut?() }
                pending.resume(throwing: DocumentError.editorTimeout)
            }
            webView.callAsyncJavaScript(body, arguments: arguments, in: nil, in: .page) { [weak self] result in
                guard let self, let pending = invocations.removeValue(forKey: id) else { return }
                deadlines.removeValue(forKey: id)?.cancel()
                pending.resume(with: result.map { Optional($0) })
            }
        }
    }

    func invalidate() {
        deadlines.values.forEach { $0.cancel() }
        deadlines.removeAll()
        let pending = Array(invocations.values)
        invocations.removeAll()
        pending.forEach { $0.resume(throwing: CocoaError(.userCancelled)) }
    }

    func dispose() {
        disposed = true
        invalidate()
        synchronizationTimedOut = nil
    }
}
