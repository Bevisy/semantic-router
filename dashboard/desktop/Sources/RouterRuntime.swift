import CryptoKit
import Darwin
import Foundation

/// The lifecycle and configuration writer for one private standalone stack.
@MainActor
final class RouterRuntime {
    private let resources: URL
    private let state: URL
    private let ports: Ports
    private let host = "127.0.0.1"
    private let tokenName = "VLLM_SR_DASHBOARD_RECIPE_TOKEN"
    private let keyName = "VSR_DESKTOP_GATEWAY_KEY"
    private var configFile: URL { state.appendingPathComponent("config.yaml") }
    private var run: Run?
    private var editing = false

    init(resources: URL, state: URL, ports: Ports) {
        self.resources = resources
        self.state = state
        self.ports = ports
    }

    var isRunning: Bool {
        guard let run, run.shutdown == nil, run.tag != nil else { return false }
        return run.router.isRunning && run.dashboard.isRunning
    }

    func ownsDashboardPort() -> Bool {
        guard let run, isRunning else { return false }
        return listeners(run.dashboard).contains(ports.dashboard)
    }

    func recentReplays(limit: Int) async throws -> Data {
        guard let run, isRunning else { throw DesktopError("本地服务未运行。") }
        let path = "/api/v1/observability/replays?limit=\(min(25, max(1, limit)))"
        let (data, response) = try await request(run, ports.management, path, bearer: run.token)
        guard response.statusCode == 200 else {
            throw DesktopError("无法读取路由记录（HTTP \(response.statusCode)）。")
        }
        return data
    }

    func start(config: Data, secrets: [String: String], adminPassword: String) async throws {
        guard run == nil, !editing else { throw DesktopError("本地路由服务正在运行或更新。") }
        guard let token = secrets[tokenName], !token.isEmpty, let key = secrets[keyName], !key.isEmpty,
              !adminPassword.isEmpty else { throw DesktopError("缺少本地服务凭据。") }
        try Task.checkCancellation()
        try checkPorts()
        let active = try Run(state: state, token: token)
        let previous = FileManager.default.fileExists(atPath: configFile.path) ? try Data(contentsOf: configFile) : nil
        run = active
        editing = true
        defer { editing = false }
        do {
            try writePrivate(config, to: configFile)
            try await launch(active, secrets: secrets, key: key, adminPassword: adminPassword)
            let tag = Self.tag(config)
            try await confirm(active, tag: tag)
            guard run === active, active.shutdown == nil, active.dashboard.isRunning else {
                throw DesktopError("Dashboard 在启动时退出。")
            }
            active.tag = tag
        } catch {
            await stop()
            if (try? Data(contentsOf: configFile)) == config {
                if let previous { try writePrivate(previous, to: configFile) }
                else { try FileManager.default.removeItem(at: configFile) }
            }
            throw error
        }
    }

    private func launch(_ active: Run, secrets: [String: String], key: String, adminPassword: String) async throws {
        let gateway = "http://\(host):\(ports.gateway)"
        var router = secrets.filter { name, _ in
            name == tokenName || name == keyName || name == "VSR_APP_KEY" || name.hasPrefix("VSR_PROVIDER_")
        }
        // The Router stores its history and replay files below this base.
        router["VLLM_SR_CONFIG_BASE_DIR"] = state.path
        router["SR_LOG_LEVEL"] = "warn"
        try spawn(active.router, "router", environment: router, arguments: [
            "--gateway", "standalone", "--listener-address", host, "--port", "0",
            "--api-bind", host, "--api-port", "\(ports.management)", "--management-auth-mode", "bearer",
            "--management-remote-exposure=false", "--metrics-bind", host, "--metrics-port", "\(ports.metrics)",
        ])
        try await waitFor(active.router, ports: [ports.gateway, ports.management, ports.metrics], service: "router")
        // The standalone listener binds before its routing pipeline is ready.
        let deadline = ContinuousClock.now + .seconds(10)
        while try await request(active, ports.gateway, "/ready").1.statusCode != 200 {
            guard ContinuousClock.now < deadline else { throw DesktopError("路由服务启动超时，请查看 router.log。") }
            try await Task.sleep(for: .milliseconds(100))
        }
        guard try await request(active, ports.management, "/api/v1/config/hash").1.statusCode == 401,
              try await request(active, ports.gateway, "/v1/models").1.statusCode == 401,
              try await request(active, ports.gateway, "/v1/models", bearer: key).1.statusCode == 200,
              run === active, active.shutdown == nil, active.router.isRunning else {
            throw DesktopError("路由服务就绪检查或身份验证失败，请查看 router.log。")
        }

        // Dashboard can use the gateway and management API. Provider and
        // System One credentials belong exclusively to the Router.
        try spawn(active.dashboard, "dashboard", environment: [
            tokenName: active.token, keyName: key, "DASHBOARD_PLAYGROUND_CLIENT_KEY_ENVS": keyName,
            "DASHBOARD_DESKTOP_MODE": "true", "DASHBOARD_ADMIN_EMAIL": "admin@desktop.invalid",
            "DASHBOARD_ADMIN_PASSWORD": adminPassword, "DASHBOARD_AUTH_DB_PATH": active.auth.appendingPathComponent("auth.db").path,
            "DASHBOARD_PACKAGED_DATA_DIR": resources.path, "VLLM_SR_CONFIG_BASE_DIR": resources.path,
        ], arguments: [
            "--bind-address", host, "--port", "\(ports.dashboard)", "--static", resources.appendingPathComponent("dist").path,
            "--router_api", "http://\(host):\(ports.management)", "--router_metrics", "http://\(host):\(ports.metrics)/metrics",
            "--envoy", gateway, "--routing-url", gateway, "--readonly", "--runtime-config-writable=false",
            "--recipe-store-writable=false", "--mcp=false",
        ])
        try await waitFor(active.dashboard, ports: [ports.dashboard], service: "dashboard")
        guard try await request(active, ports.dashboard, "/healthz").1.statusCode == 200,
              try await request(active, ports.dashboard, "/api/auth/me").1.statusCode == 401,
              try await request(active, ports.dashboard, "/").1.statusCode == 200 else {
            throw DesktopError("Dashboard 启动失败，请查看 dashboard.log。")
        }
    }

    private func spawn(_ child: Process, _ name: String, environment: [String: String], arguments: [String]) throws {
        let log = state.appendingPathComponent(name + ".log")
        try writePrivate(Data(), to: log)
        let output = try FileHandle(forWritingTo: log)
        defer { try? output.close() }
        child.standardOutput = output
        child.standardError = output
        // Process gives each helper a process group. Verify that isolation
        // before starting a credential-free reader in the same group. The
        // app alone holds the write end, so even SIGKILL delivers EOF. Using
        // group 0 avoids stale PIDs, and exec preserves the listener's PID.
        let lifetime = Pipe()
        child.standardInput = lifetime
        child.executableURL = URL(fileURLWithPath: "/bin/sh")
        child.currentDirectoryURL = state
        let launch = """
        [ "$(/bin/ps -o pgid= -p "$$")" -eq "$$" ] || exit 1
        /usr/bin/env -i /bin/sh -c 'read -r end; kill -KILL 0' <&0 &
        exec "$@" </dev/null
        """
        child.arguments = ["-c", launch, name, resources.appendingPathComponent(name).path, "--config", configFile.path] + arguments
        child.environment = environment.merging([
            "HOME": state.path, "TMPDIR": state.path, "PATH": "/usr/bin:/bin", "VLLM_SR_GATEWAY": "standalone",
        ]) { _, value in value }
        child.terminationHandler = { [weak self] finished in
            try? lifetime.fileHandleForWriting.close()
            Task { @MainActor in
                guard let self, let active = self.run, active.shutdown == nil,
                      finished === active.router || finished === active.dashboard else { return }
                await self.stop()
            }
        }
        try child.run()
    }

    func stop() async {
        guard let active = run else { return }
        if let shutdown = active.shutdown { return await shutdown.value }
        active.http.invalidateAndCancel()
        // Allow graceful draining even if the caller has already been cancelled.
        let shutdown = Task {
            let children = [active.dashboard, active.router].filter(\.isRunning)
            for child in children { child.terminate() }
            let deadline = ContinuousClock.now + .seconds(5)
            while children.contains(where: \.isRunning), ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(50))
            }
            for child in children where child.isRunning { kill(child.processIdentifier, SIGKILL) }
            let limit = ContinuousClock.now + .seconds(1)
            while children.contains(where: \.isRunning), ContinuousClock.now < limit {
                try? await Task.sleep(for: .milliseconds(25))
            }
            try? FileManager.default.removeItem(at: active.auth)
            if run === active { run = nil }
        }
        active.shutdown = shutdown
        await shutdown.value
    }

    // MARK: - Conditional configuration publication

    private struct Plan: Decodable {
        let current_etag: String
        let candidate_etag: String
    }

    private struct Publication: Decodable {
        let source_config_hash: String
        let generated_runtime_hash: String
        let active_runtime_hash: String?
        let activation_status: String
    }

    func apply(config: Data) async throws {
        guard let active = run, let current = active.tag, isRunning, !editing else {
            throw DesktopError("请等待本地服务完成启动或更新。")
        }
        editing = true
        defer { editing = false }
        let previous = try Data(contentsOf: configFile)
        let change = try await request(active, ports.management, "/api/v1/config/plan", bearer: active.token,
                                       json: ["mode": "replace", "yaml": String(decoding: config, as: UTF8.self)])
        guard change.1.statusCode == 200 else {
            throw DesktopError("路由服务拒绝了这份配置（HTTP \(change.1.statusCode)）。")
        }
        let plan = try JSONDecoder().decode(Plan.self, from: change.0)
        guard plan.current_etag == current, Self.tag(previous) == current else {
            throw DesktopError("其他程序已修改路由配置，请重新加载后再编辑。")
        }
        do {
            try await publish(active, config, replacing: current, expected: plan.candidate_etag)
        } catch {
            // A 503 or a lost response may follow a successful write. Roll back
            // only our candidate, preserving any intervening writer's revision.
            if (try? Data(contentsOf: configFile)).map(Self.tag) == plan.candidate_etag, plan.candidate_etag != current {
                do {
                    try await publish(active, previous, replacing: plan.candidate_etag, expected: nil)
                } catch {
                    await stop()
                    if (try? Data(contentsOf: configFile)).map(Self.tag) == plan.candidate_etag {
                        try writePrivate(previous, to: configFile)
                    }
                    throw DesktopError("无法确认回滚，本地路由已停止。请重启以加载之前的设置。")
                }
            }
            throw error
        }
    }

    private func publish(_ active: Run, _ config: Data, replacing: String, expected: String?) async throws {
        let (_, response) = try await request(active, ports.management, "/api/v1/config", bearer: active.token,
                                               json: ["yaml": String(decoding: config, as: UTF8.self)], matching: replacing)
        guard [200, 202].contains(response.statusCode), let tag = response.value(forHTTPHeaderField: "ETag"),
              expected == nil || tag == expected else {
            throw DesktopError("路由服务未能应用更新（HTTP \(response.statusCode)）。")
        }
        try await confirm(active, tag: tag)
        active.tag = tag
    }

    private func confirm(_ active: Run, tag: String) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        repeat {
            let (data, response) = try await request(active, ports.management, "/api/v1/config/hash", bearer: active.token)
            guard response.statusCode == 200 else { break }
            let status = try JSONDecoder().decode(Publication.self, from: data)
            guard "\"" + status.source_config_hash + "\"" == tag,
                  status.generated_runtime_hash == status.source_config_hash else { break }
            if status.activation_status == "active", status.active_runtime_hash == status.source_config_hash { return }
            guard status.activation_status == "pending" else { break }
            try await Task.sleep(for: .milliseconds(150))
        } while ContinuousClock.now < deadline
        throw DesktopError("路由配置未生效，请查看 router.log。")
    }

    private static func tag(_ data: Data) -> String {
        "\"" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() + "\""
    }

    private func request(_ active: Run, _ port: Int, _ path: String, bearer: String? = nil,
                         json: [String: String]? = nil, matching: String? = nil) async throws -> (Data, HTTPURLResponse) {
        let owner = port == ports.dashboard ? active.dashboard : active.router
        guard run === active, active.shutdown == nil, owner.isRunning, listeners(owner).contains(port),
              let url = URL(string: "http://\(host):\(port)\(path)") else {
            throw DesktopError("端口 \(port) 已不属于本地服务。")
        }
        var request = URLRequest(url: url, timeoutInterval: matching == nil ? 5 : 25)
        if let bearer { request.setValue("Bearer " + bearer, forHTTPHeaderField: "Authorization") }
        if let json {
            request.httpMethod = matching == nil ? "POST" : "PUT"
            request.setValue(matching, forHTTPHeaderField: "If-Match")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(json)
        }
        let (data, response) = try await active.http.data(for: request)
        guard let http = response as? HTTPURLResponse, run === active, active.shutdown == nil, owner.isRunning else {
            throw DesktopError("本地服务已停止。")
        }
        return (data, http)
    }

    // MARK: - Process and state ownership

    private func checkPorts() throws {
        let requested = [ports.gateway, ports.management, ports.dashboard, ports.metrics]
        guard Set(requested).count == requested.count, requested.allSatisfy({ (1...65535).contains($0) }) else {
            throw DesktopError("请选择四个不同的 TCP 端口。")
        }
        for port in requested {
            let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
            guard fd >= 0 else { throw DesktopError("无法检查本地 TCP 端口。") }
            defer { close(fd) }
            var reuse: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout.size(ofValue: reuse)))
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
            addr.sin_port = UInt16(port).bigEndian
            let bound = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
            guard bound == 0, listen(fd, 1) == 0 else { throw DesktopError("本地端口 \(port) 不可用，请检查端口占用。") }
        }
    }

    private func waitFor(_ child: Process, ports expected: Set<Int>, service: String) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while child.isRunning, ContinuousClock.now < deadline {
            if listeners(child) == expected { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw DesktopError("\(service) 未能在指定端口启动，请查看 \(service).log。")
    }

    // A successful bind probe is racy. Check the actual PID's listening
    // sockets before sending any credentials to loopback.
    private func listeners(_ child: Process) -> Set<Int> {
        let pid = child.processIdentifier
        let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard bytes > 0 else { return [] }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(bytes) / stride + 16)
        let used = descriptors.withUnsafeMutableBytes { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)) }
        guard used > 0 else { return [] }
        var result = Set<Int>()
        for fd in descriptors.prefix(Int(used) / stride) where fd.proc_fdtype == PROX_FDTYPE_SOCKET {
            var info = socket_fdinfo()
            let size = Int32(MemoryLayout<socket_fdinfo>.size)
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &info, size) == size,
                  info.psi.soi_protocol == IPPROTO_TCP, info.psi.soi_proto.pri_tcp.tcpsi_state == TSI_S_LISTEN else { continue }
            let local = info.psi.soi_proto.pri_tcp.tcpsi_ini
            guard info.psi.soi_family == AF_INET, local.insi_laddr.ina_46.i46a_addr4.s_addr == INADDR_LOOPBACK.bigEndian else { return [] }
            result.insert(Int(UInt16(bigEndian: UInt16(truncatingIfNeeded: local.insi_lport))))
        }
        return result
    }

    private func writePrivate(_ data: Data, to file: URL) throws {
        try data.write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}

private final class Run {
    let router = Process()
    let dashboard = Process()
    let token: String
    let auth: URL
    let http: URLSession
    var tag: String?
    var shutdown: Task<Void, Never>?
    private let lock: FileHandle

    init(state: URL, token: String) throws {
        self.token = token
        let files = FileManager.default
        try files.createDirectory(at: state, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let attrs = try files.attributesOfItem(atPath: state.path)
        guard attrs[.type] as? FileAttributeType == .typeDirectory,
              attrs[.ownerAccountID] as? UInt32 == getuid(),
              let mode = attrs[.posixPermissions] as? Int, mode & 0o077 == 0 else {
            throw DesktopError("应用数据目录需要由当前用户独占。")
        }
        let fd = open(state.appendingPathComponent(".runtime.lock").path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw DesktopError("无法锁定应用数据目录。") }
        lock = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw DesktopError("另一个实例正在使用此应用数据目录。") }
        Self.clearInterruptedSession(in: state)
        auth = state.appendingPathComponent("auth-" + UUID().uuidString)
        try files.createDirectory(at: auth, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try Data(auth.lastPathComponent.utf8).write(to: state.appendingPathComponent(".dashboard-session"), options: .atomic)
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForResource = 30
        http = URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
    }

    // SIGKILL bypasses normal cleanup. Under the exclusive runtime lock, remove
    // only the previous session's SQLite files, preserving unrelated contents.
    private static func clearInterruptedSession(in state: URL) {
        let files = FileManager.default
        guard let name = try? String(contentsOf: state.appendingPathComponent(".dashboard-session"), encoding: .utf8),
              let id = UUID(uuidString: String(name.dropFirst(5))), name == "auth-" + id.uuidString else { return }
        let previous = state.appendingPathComponent(name)
        guard let attributes = try? files.attributesOfItem(atPath: previous.path),
              attributes[.type] as? FileAttributeType == .typeDirectory,
              attributes[.ownerAccountID] as? UInt32 == getuid() else { return }
        for database in ["auth.db", "status.sqlite"] {
            for suffix in ["", "-wal", "-shm", "-journal"] {
                let path = previous.appendingPathComponent(database + suffix).path
                if (try? files.attributesOfItem(atPath: path)[.type]) as? FileAttributeType == .typeRegular {
                    try? files.removeItem(atPath: path)
                }
            }
        }
        rmdir(previous.path)
    }

    deinit {
        http.invalidateAndCancel()
        for child in [dashboard, router] where child.isRunning { child.terminate() }
        try? FileManager.default.removeItem(at: auth)
    }
}

private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
