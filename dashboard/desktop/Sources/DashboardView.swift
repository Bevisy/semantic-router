import Combine
import SwiftUI
import WebKit

private typealias DashboardState<Value> = SwiftUI.State<Value>

/// Each presentation (and retry) gets a new browser and cookie store.
@MainActor
struct DashboardView: View {
    let port: Int
    let adminPassword: String
    let path: String
    let ownsPort: @MainActor () -> Bool
    @DashboardState private var phase = DashboardSession.Phase.loading

    var body: some View {
        if phase == .failed {
            ContentUnavailableView {
                Label("无法打开控制台", systemImage: "exclamationmark.triangle")
            } description: {
                Text("请确认本地路由服务正在运行，然后重新连接。")
            } actions: {
                Button("重试") { phase = .loading }
            }
        } else {
            Browser(port: port, adminPassword: adminPassword, path: path, ownsPort: ownsPort, phase: $phase)
                .opacity(phase == .ready ? 1 : 0)
                .overlay {
                    if phase == .loading { ProgressView("正在连接本地控制台…") }
                }
        }
    }

    private struct Browser: NSViewRepresentable {
        let port: Int
        let adminPassword: String
        let path: String
        let ownsPort: @MainActor () -> Bool
        @Binding var phase: DashboardSession.Phase

        func makeCoordinator() -> DashboardSession {
            DashboardSession(port: port, ownsPort: ownsPort) { phase = $0 }
        }

        func makeNSView(context: Context) -> WKWebView {
            context.coordinator.open(path: path, adminPassword: adminPassword)
        }

        func updateNSView(_ view: WKWebView, context: Context) {}

        static func dismantleNSView(_ view: WKWebView, coordinator: DashboardSession) {
            coordinator.stop(view)
        }
    }
}

@MainActor
final class DashboardSession: NSObject, WKNavigationDelegate {
    enum Phase { case loading, ready, failed }

    private let port: Int
    private let ownsPort: @MainActor () -> Bool
    private let update: (Phase) -> Void
    private var startup: Task<Void, Never>?
    private var location: AnyCancellable?
    private var origin: String { "http://127.0.0.1:\(port)" }

    init(port: Int, ownsPort: @escaping @MainActor () -> Bool, update: @escaping (Phase) -> Void) {
        self.port = port
        self.ownsPort = ownsPort
        self.update = update
    }

    func open(path: String, adminPassword: String) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.websiteDataStore.proxyConfigurations = []
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = self
        // React navigates with history.replaceState on sign-out or session
        // expiry. That does not start a WebKit navigation.
        location = view.publisher(for: \.url).sink { [weak self] url in
            if url?.path == "/login" { self?.update(.failed) }
        }
        startup = Task {
            do {
                guard (1...65535).contains(port), path.hasPrefix("/"), !path.hasPrefix("//"),
                      let url = URL(string: origin + path), permits(url), !adminPassword.isEmpty else {
                    throw URLError(.badURL)
                }
                try await installRules(on: view)
                let cookies = try await authenticate(adminPassword)
                for cookie in cookies {
                    await config.websiteDataStore.httpCookieStore.setCookie(cookie)
                }
                try checkOwner()
                view.load(URLRequest(url: url, timeoutInterval: 15))
            } catch {
                if !Task.isCancelled { update(.failed) }
            }
        }
        return view
    }

    func stop(_ view: WKWebView) {
        startup?.cancel()
        location = nil
        view.navigationDelegate = nil
        view.stopLoading()
    }

    func permits(_ url: URL?) -> Bool {
        guard let url else { return false }
        return url.scheme == "http" && url.host == "127.0.0.1" && url.port == port
            && url.user == nil && url.password == nil
    }

    private func checkOwner() throws {
        try Task.checkCancellation()
        guard ownsPort() else { throw URLError(.cannotConnectToHost) }
    }

    // Cookies span ports on a host. A navigation delegate alone misses
    // requests from images, stylesheets and fetch.
    private func installRules(on view: WKWebView) async throws {
        let rules = #"""
        [
          {"trigger":{"url-filter":".*"},"action":{"type":"block"}},
          {"trigger":{"url-filter":"^http://127\\.0\\.0\\.1:\#(port)/"},"action":{"type":"ignore-previous-rules"}}
        ]
        """#
        let list = try await WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "LocalDashboard", encodedContentRuleList: rules)
        guard let list else { throw URLError(.cannotLoadFromNetwork) }
        view.configuration.userContentController.add(list)
    }

    private func authenticate(_ password: String) async throws -> [HTTPCookie] {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForResource = 10
        let session = URLSession(configuration: config, delegate: RejectRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        let email = "admin@desktop.invalid"
        guard let login = URL(string: origin + "/api/auth/login"),
              let me = URL(string: origin + "/api/auth/me") else { throw URLError(.badURL) }
        var request = URLRequest(url: login)
        request.httpMethod = "POST"
        request.setValue(origin, forHTTPHeaderField: "Origin")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["email": email, "password": password])
        try checkOwner()
        let (_, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.userAuthenticationRequired) }

        struct Identity: Decodable {
            struct User: Decodable { let id: String, email: String }
            let user: User
        }
        try checkOwner()
        let (data, verification) = try await session.data(from: me)
        guard (verification as? HTTPURLResponse)?.statusCode == 200,
              let user = try? JSONDecoder().decode(Identity.self, from: data).user,
              !user.id.isEmpty, user.email == email else { throw URLError(.userAuthenticationRequired) }

        // Copy the server cookies verbatim, including HttpOnly and SameSite.
        // The Dashboard reads only vsr_csrf to authorize mutations.
        let cookies = config.httpCookieStorage?.cookies(for: me) ?? []
        func cookie(_ name: String, httpOnly: Bool) throws -> HTTPCookie {
            guard let match = cookies.first(where: { $0.name == name }),
                  match.domain == "127.0.0.1", match.path == "/", !match.value.isEmpty,
                  match.isHTTPOnly == httpOnly else { throw URLError(.userAuthenticationRequired) }
            return match
        }
        return try [cookie("vsr_session", httpOnly: true), cookie("vsr_csrf", httpOnly: false)]
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard action.targetFrame != nil, permits(action.request.url) else { return .cancel }
        guard ownsPort() else { update(.failed); return .cancel }
        return .allow
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        guard permits(response.response.url), response.canShowMIMEType,
              (response.response as? HTTPURLResponse)?.statusCode == 200 else {
            if response.isForMainFrame { update(.failed) }
            return .cancel
        }
        return .allow
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        update(permits(webView.url) && webView.url?.path != "/login" && ownsPort() ? .ready : .failed)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        update(.failed)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        update(.failed)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        update(.failed)
    }
}

private final class RejectRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
