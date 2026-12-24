import Combine
import CryptoKit
import SwiftUI
import WebKit

@MainActor
private enum RuleCompiler {
    private static var cached: [String: WKContentRuleList] = [:]
    private static var pending: [String: Task<WKContentRuleList, Error>] = [:]

    static func compile(_ exceptions: Set<String>) async throws -> WKContentRuleList {
        let json = try BrowserPolicy.contentRules(allowing: exceptions)
        let key = SHA256.hash(data: Data(json.utf8)).map { String(format: "%02x", $0) }.joined()
        if let result = cached[key] { return result }
        if let running = pending[key] { return try await running.value }
        let work = Task { @MainActor () throws -> WKContentRuleList in
            try await withCheckedThrowingContinuation { continuation in
                WKContentRuleListStore.default().compileContentRuleList(forIdentifier: key, encodedContentRuleList: json) { list, error in
                    if let list { continuation.resume(returning: list) }
                    else { continuation.resume(throwing: error ?? WorkspaceIssue.invalidData) }
                }
            }
        }
        pending[key] = work
        defer { pending[key] = nil }
        let result = try await work.value
        if cached.count > 24 { cached.removeAll() }
        cached[key] = result
        return result
    }
}

struct PageDialog {
    enum Kind { case alert, confirm, prompt }
    let kind: Kind
    let title: String
    let message: String
    let initial: String
}

@Observable @MainActor
final class BrowserTab: NSObject, WKNavigationDelegate, WKUIDelegate {
    let id = UUID()
    let webView: WKWebView
    let environment: UUID
    private let shelf: DownloadShelf
    private let denyMedia: Bool
    var dialog: PageDialog?
    private var reply: CheckedContinuation<String?, Never>?
    private var rulesToken = UUID()
    private var closed = false
    private var installed = false
    private var queued: URLRequest?
    private var exceptions = Set<String>()
    @ObservationIgnored private var subscriptions = Set<AnyCancellable>()
    var onNewTab: ((URLRequest) -> Void)?
    var onNavigation: (() -> Void)?
    var onVisit: ((URL, String) -> Void)?
    var title = "新标签页"
    var address = ""
    var back = false
    var forward = false
    var progress = 0.0
    var loading = false
    var ready = false
    var error: String?
    var thumbnail: UIImage?
    var desktop: Bool
    var zoom = 1.0
    var home: Bool { address.isEmpty || address == "about:blank" }

    init(profile: BrowserProfile, store: WKWebsiteDataStore, shelf: DownloadShelf) throws {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = store
        configuration.allowsInlineMediaPlayback = true
        try FingerprintEngine.install(profile.fingerprint, in: configuration.userContentController)
        environment = profile.id
        denyMedia = profile.fingerprint.media
        desktop = [.mac, .windows].contains(profile.fingerprint.os)
        self.shelf = shelf
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.customUserAgent = profile.fingerprint.userAgent
        webView.allowsBackForwardNavigationGestures = true
        webView.publisher(for: \.title).sink { [weak self] in self?.title = $0?.isEmpty == false ? ($0 ?? "") : "新标签页" }.store(in: &subscriptions)
        webView.publisher(for: \.url).sink { [weak self] in self?.address = $0?.absoluteString ?? "" }.store(in: &subscriptions)
        webView.publisher(for: \.isLoading).sink { [weak self] in self?.loading = $0 }.store(in: &subscriptions)
        webView.publisher(for: \.estimatedProgress).sink { [weak self] in self?.progress = $0 }.store(in: &subscriptions)
        webView.publisher(for: \.canGoBack).sink { [weak self] in self?.back = $0 }.store(in: &subscriptions)
        webView.publisher(for: \.canGoForward).sink { [weak self] in self?.forward = $0 }.store(in: &subscriptions)
    }

    func prepare(_ hosts: Set<String>, request: URLRequest?) {
        queued = request
        replaceRules(hosts)
    }

    func replaceRules(_ hosts: Set<String>) {
        exceptions = hosts
        let token = UUID()
        rulesToken = token
        error = nil
        Task {
            do {
                let compiled = try await RuleCompiler.compile(hosts)
                guard token == rulesToken, !closed else { return }
                let controller = webView.configuration.userContentController
                controller.removeAllContentRuleLists()
                controller.add(compiled)
                if installed { webView.reload(); return }
                installed = true
                if let queued { webView.load(queued) }
                else { webView.loadHTMLString("<!doctype html><title>新标签页</title>", baseURL: nil) }
                queued = nil
            } catch {
                if token == rulesToken {
                    self.error = RustCoreBridge.sanitizeDiagnosticText(raw: "拦截规则编译失败。\(error.localizedDescription)")
                }
            }
        }
    }

    func visit(_ raw: String) {
        guard let url = BrowserPolicy.address(raw) else { error = "请检查网址或搜索文字。"; return }
        error = nil
        let request = URLRequest(url: url)
        if installed { webView.load(request) }
        else { queued = request; replaceRules(exceptions) }
    }

    func retry() {
        error = nil
        if !installed { replaceRules(exceptions) }
        else if let request = failedRequest { webView.load(request) }
        else { webView.reload() }
    }

    func capture() {
        guard !closed, !home, webView.bounds.width > 0, webView.bounds.height > 0 else { return }
        let config = WKSnapshotConfiguration()
        config.snapshotWidth = 320
        webView.takeSnapshot(with: config) { [weak self] image, _ in
            if let image { self?.thumbnail = image }
        }
    }

    func invalidate() {
        closed = true
        answer(nil)
        webView.uiDelegate = nil
        webView.navigationDelegate = nil
        webView.stopLoading()
        subscriptions.removeAll()
        onNewTab = nil
        onNavigation = nil
        onVisit = nil
        thumbnail = nil
    }

    func webView(_ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin,
                 initiatedBy frame: WKFrameInfo, type: WKMediaCaptureType) async -> WKPermissionDecision {
        if closed || denyMedia || webView.window == nil || !frame.isMainFrame { return .deny }
        return .prompt
    }

    private func present(_ kind: PageDialog.Kind, frame: WKFrameInfo, message: String,
                         initial: String = "") async -> String? {
        guard !closed, webView.window != nil, reply == nil else { return nil }
        let host = frame.securityOrigin.host
        let title = host.isEmpty ? "网页对话框" : "网页 · " + host
        return await withCheckedContinuation { channel in
            reply = channel
            dialog = PageDialog(kind: kind, title: title, message: String(message.prefix(1500)), initial: initial)
        }
    }

    func answer(_ value: String?) {
        let pending = reply
        reply = nil
        dialog = nil
        pending?.resume(returning: value)
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo) async {
        _ = await present(.alert, frame: frame, message: message)
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo) async -> Bool {
        await present(.confirm, frame: frame, message: message) != nil
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?, initiatedByFrame frame: WKFrameInfo) async -> String? {
        await present(.prompt, frame: frame, message: prompt, initial: defaultText ?? "")
    }

    private var failedRequest: URLRequest?
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 preferences: WKWebpagePreferences) async -> (WKNavigationActionPolicy, WKWebpagePreferences) {
        guard !closed else { return (.cancel, preferences) }
        if action.targetFrame?.isMainFrame == true {
            preferences.preferredContentMode = desktop ? .desktop : .mobile
        }
        if action.shouldPerformDownload { return (.download, preferences) }
        if action.targetFrame == nil {
            if action.navigationType == .linkActivated,
               ["http", "https"].contains(action.request.url?.scheme?.lowercased() ?? "") {
                onNewTab?(action.request)
            }
            return (.cancel, preferences)
        }
        if action.targetFrame?.isMainFrame == true {
            guard ["http", "https", "about", "blob"].contains(action.request.url?.scheme?.lowercased() ?? "") else {
                return (.cancel, preferences)
            }
            failedRequest = action.request.httpMethod == "GET" ? action.request : nil
        }
        return (.allow, preferences)
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        if closed { return .cancel }
        let disposition = (response.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition")
        if disposition?.lowercased().hasPrefix("attachment") == true || !response.canShowMIMEType {
            return response.isForMainFrame ? .download : .cancel
        }
        return .allow
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        shelf.accept(download, in: environment)
    }
    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        shelf.accept(download, in: environment)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        if ready { onNavigation?() }
        ready = false
        error = nil
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        failedRequest = nil
        ready = true
        if !closed, let url = webView.url { onVisit?(url, webView.title ?? "") }
        capture()
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { fail(error) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { fail(error) }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        answer(nil)
        ready = false
        error = "页面进程已停止，请重新载入。"
        onNavigation?()
    }
    private func fail(_ problem: Error) {
        let failure = problem as NSError
        if failure.code == NSURLErrorCancelled || (failure.domain == "WebKitErrorDomain" && failure.code == 102) { return }
        error = RustCoreBridge.sanitizeDiagnosticText(raw: problem.localizedDescription)
    }
}

struct WebSurface: UIViewRepresentable {
    let tab: BrowserTab
    func makeUIView(context: Context) -> WKWebView { tab.webView }
    func updateUIView(_ view: WKWebView, context: Context) {
        if view.pageZoom != CGFloat(tab.zoom) { view.pageZoom = CGFloat(tab.zoom) }
    }
}
