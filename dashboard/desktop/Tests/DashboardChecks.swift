import AppKit
import WebKit

// A real WebKit process and the staged Dashboard, with no visible windows,
// Keychain access, external provider or user settings.
@main @MainActor
struct DashboardChecks {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        Task {
            do {
                try await run()
                print("Dashboard session, Playground, request history and origin isolation passed")
                exit(0)
            } catch {
                print("Dashboard checks failed:", (error as? DesktopError)?.message ?? "unexpected error")
                exit(1)
            }
        }
        app.run()
    }

    private static func run() async throws {
        guard CommandLine.arguments.count == 2 else { throw DesktopError("Usage: DashboardChecks RESOURCES") }
        let resources = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let files = FileManager.default
        let state = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: state) }
        let ports = try (0..<5).map { _ in try LocalPort() }
        defer { ports.forEach { $0.closeSocket() } }
        let local = Ports(gateway: ports[0].port, management: ports[1].port, dashboard: ports[2].port, metrics: ports[3].port)
        let runtime = RouterRuntime(resources: resources, state: state, ports: local)
        let sink = ports[4]
        let provider = Provider(name: "Local", baseURL: "http://127.0.0.1:\(sink.port)/v1", models: ["test"])
        let config = try RouterConfig.render(DesktopSettings(providers: [provider]), ports: local)
        let admin = UUID().uuidString
        let secrets = [
            "VLLM_SR_DASHBOARD_RECIPE_TOKEN": (UUID().uuidString + UUID().uuidString).replacingOccurrences(of: "-", with: ""),
            "VSR_DESKTOP_GATEWAY_KEY": UUID().uuidString,
        ]
        ports.prefix(4).forEach { $0.closeSocket() }
        do {
            try await runtime.start(config: config, secrets: secrets, adminPassword: admin)
            try await checkRefusal(port: sink.port, admin: admin, ownsPort: { false })
            try check(sink.isUntouched, "login sent to unowned port")
            try await checkRedirect(sink: sink)
            try await checkRefusal(port: local.dashboard, admin: UUID().uuidString, ownsPort: runtime.ownsDashboardPort)
            try await render("/playground", port: local.dashboard, admin: admin, runtime: runtime, sink: sink)
            try await render("/observe/requests", port: local.dashboard, admin: admin, runtime: runtime, sink: sink)
            await runtime.stop()
        } catch {
            await runtime.stop()
            throw error
        }
    }

    private static func checkRefusal(port: Int, admin: String, ownsPort: @escaping @MainActor () -> Bool) async throws {
        var phase = DashboardSession.Phase.loading
        let session = DashboardSession(port: port, ownsPort: ownsPort) { phase = $0 }
        let view = session.open(path: "/playground", adminPassword: admin)
        defer { session.stop(view) }
        try await wait("invalid login did not fail") { phase == .failed }
        try check(view.url == nil, "navigated without authentication")
    }

    // A 307 would resend the login body to the new origin if followed.
    private static func checkRedirect(sink: LocalPort) async throws {
        let server = try LocalPort()
        defer { server.closeSocket() }
        var phase = DashboardSession.Phase.loading
        let session = DashboardSession(port: server.port, ownsPort: { true }) { phase = $0 }
        let view = session.open(path: "/playground", adminPassword: UUID().uuidString)
        defer { session.stop(view) }

        var client: Int32 = -1
        try await wait("login did not reach redirect fixture") {
            client = accept(server.fd, nil, nil)
            return client >= 0
        }
        defer { close(client) }
        var buffer = [UInt8](repeating: 0, count: 8192)
        try await wait("missing login request") { recv(client, &buffer, buffer.count, MSG_DONTWAIT) > 0 }
        let reply = "HTTP/1.1 307 Temporary Redirect\r\nLocation: http://127.0.0.1:\(sink.port)/\r\nContent-Length: 0\r\n\r\n"
        let sent = reply.withCString { send(client, $0, reply.utf8.count, 0) }
        try check(sent == reply.utf8.count, "could not send redirect")
        try await wait("login redirect did not fail") { phase == .failed }
        try check(sink.isUntouched, "login redirect followed")
    }

    private static func render(_ path: String, port: Int, admin: String, runtime: RouterRuntime, sink: LocalPort) async throws {
        var phase = DashboardSession.Phase.loading
        let session = DashboardSession(port: port, ownsPort: runtime.ownsDashboardPort) { phase = $0 }
        for target in ["https://127.0.0.1:\(port)/", "http://localhost:\(port)/", "http://user@127.0.0.1:\(port)/",
                       "http://127.0.0.1:\(sink.port)/", "file:///tmp/"] {
            try check(!session.permits(URL(string: target)), "allowed foreign origin")
        }

        let view = session.open(path: path, adminPassword: admin)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = view
        defer { session.stop(view); window.contentView = nil }

        try await wait("load timed out") { phase != .loading }
        try check(phase == .ready, "login or navigation failed")
        try check(!view.configuration.websiteDataStore.isPersistent, "persistent browser")
        let selector = path == "/playground" ? "main textarea" : #"main [aria-label="Requests views"]"#
        try await wait("authenticated page did not render " + path) {
            let rendered = try await view.evaluateJavaScript("!!document.querySelector('\(selector)')")
            return rendered as? Bool == true && view.url?.path == path
        }
        let authenticated = try await view.callAsyncJavaScript("""
            const response = await fetch('/api/auth/me')
            return response.status === 200 && !!(await response.json()).user?.id
                && document.cookie.includes('vsr_csrf=') && !document.cookie.includes('vsr_session=')
            """, arguments: [:], in: nil, contentWorld: .page)
        try check(authenticated as? Bool == true, "browser authentication or cookie visibility failed")

        // CORS alone can still send cookies to another port on this host.
        let blocked = try await view.callAsyncJavaScript("""
            try {
                await fetch(url, {credentials: 'include', mode: 'no-cors', signal: AbortSignal.timeout(1500)})
                return false
            } catch (e) { return e.name !== 'TimeoutError' }
            """, arguments: ["url": "http://127.0.0.1:\(sink.port)/"], in: nil, contentWorld: .page)
        try check(blocked as? Bool == true && sink.isUntouched, "request reached another loopback port")

        _ = try await view.callAsyncJavaScript("""
            const link = document.createElement('a')
            link.href = url
            document.body.append(link)
            link.click()
            link.remove()
            return await new Promise(resolve => setTimeout(() => resolve(true), 500))
            """, arguments: ["url": "http://127.0.0.1:\(sink.port)/"], in: nil, contentWorld: .page)
        try check(sink.receivedNoData, "foreign navigation sent request bytes")
        try check(view.url?.path == path, "foreign navigation changed the page")
        try check(phase == .ready, "foreign navigation disrupted the session")

        let signedOut = try await view.callAsyncJavaScript("""
            const response = await fetch('/api/auth/logout', {method: 'POST'})
            if (response.ok) history.replaceState(null, '', '/login')
            return response.ok
            """, arguments: [:], in: nil, contentWorld: .page)
        try check(signedOut as? Bool == true, "session could not make a CSRF-protected request")
        try await wait("sign-out did not restore the native retry action") { phase == .failed }
    }

    private static func wait(_ failure: String, until ready: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while try await !ready() {
            guard ContinuousClock.now < deadline else { throw DesktopError(failure) }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    private static func check(_ result: Bool, _ message: String) throws {
        if !result { throw DesktopError(message) }
    }
}

private final class LocalPort {
    private(set) var fd: Int32
    let port: Int

    init() throws {
        let handle = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        var address = sockaddr_in()
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        address.sin_len = UInt8(size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        let success = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(handle, $0, size) == 0 && listen(handle, 4) == 0 && getsockname(handle, $0, &size) == 0
            }
        }
        guard success, fcntl(handle, F_SETFL, O_NONBLOCK) == 0 else {
            close(handle)
            throw DesktopError("Unable to reserve test port")
        }
        fd = handle
        port = Int(UInt16(bigEndian: address.sin_port))
    }

    var isUntouched: Bool {
        let connection = accept(fd, nil, nil)
        guard connection >= 0 else { return errno == EWOULDBLOCK }
        close(connection)
        return false
    }

    // WebKit can speculatively open TCP before navigation policy runs. Even
    // the first byte of a request on one of these sockets would be a failure.
    var receivedNoData: Bool {
        while true {
            let client = accept(fd, nil, nil)
            guard client >= 0 else { return errno == EWOULDBLOCK }
            var byte: UInt8 = 0
            let count = recv(client, &byte, 1, MSG_DONTWAIT)
            let empty = count == 0 || (count < 0 && errno == EWOULDBLOCK)
            close(client)
            if !empty { return false }
        }
    }

    func closeSocket() {
        if fd >= 0 { close(fd); fd = -1 }
    }

    deinit { closeSocket() }
}
