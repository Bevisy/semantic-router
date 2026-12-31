import Darwin
import Foundation

// Run against a staged macOS resource directory containing router, dashboard
// and dist. No Keychain, external endpoints, model downloads or live credentials.
@main @MainActor
struct RuntimeChecks {
    private static let manager = FileManager.default

    static func main() async throws {
        let args = CommandLine.arguments
        let crash = args.count == 4 && args[2] == "--crash-on-ready"
        guard args.count == 2 || crash else { throw DesktopError("Usage: RuntimeChecks RESOURCES") }
        let resources = URL(fileURLWithPath: args[1], isDirectory: true)
        let root = crash ? URL(fileURLWithPath: args[3], isDirectory: true) : manager.temporaryDirectory
        let temp = root.resolvingSymlinksInPath().appendingPathComponent("desktop-test-" + UUID().uuidString)
        defer { try? manager.removeItem(at: temp) }

        let sockets = try (0..<5).map { try Reservation(listening: $0 == 0) }
        defer { sockets.forEach { $0.release() } }
        let ports = Ports(gateway: sockets[0].port, management: sockets[1].port,
                          dashboard: sockets[2].port, metrics: sockets[3].port)
        let runtime = RouterRuntime(resources: resources, state: temp, ports: ports)
        let provider = Provider(name: "Fixture", baseURL: "http://127.0.0.1:\(sockets[4].port)/v1",
                                models: ["small", "large"], requiresKey: true)
        var settings = DesktopSettings(providers: [provider])
        settings.standard = settings.models[0]
        settings.advanced = settings.models[1]
        settings.decisionEndpoint = "http://127.0.0.1:\(sockets[4].port)/v1/systemone"
        let fixed = try RouterConfig.render(settings, ports: ports)
        settings.routes[.desktop] = .automatic
        let automatic = try RouterConfig.render(settings, ports: ports)
        let token = (UUID().uuidString + UUID().uuidString).replacingOccurrences(of: "-", with: "")
        let key = UUID().uuidString
        let admin = UUID().uuidString
        let secrets = ["VLLM_SR_DASHBOARD_RECIPE_TOKEN": token, "VSR_DESKTOP_GATEWAY_KEY": key,
                       "VSR_APP_KEY": UUID().uuidString, provider.keyVariable: UUID().uuidString]
        let config = temp.appendingPathComponent("config.yaml")
        do {
            try await refused("occupied port") {
                try await runtime.start(config: fixed, secrets: secrets, adminPassword: admin)
            }
            try check(!manager.fileExists(atPath: config.path), "occupied port touched state")
            sockets.prefix(4).forEach { $0.release() }
            let previous = temp.appendingPathComponent("auth-" + UUID().uuidString)
            try manager.createDirectory(at: previous, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try Data(previous.lastPathComponent.utf8).write(to: temp.appendingPathComponent(".dashboard-session"))
            let orphan = previous.appendingPathComponent("auth.db")
            let preserved = previous.appendingPathComponent("unrelated.txt")
            try Data().write(to: orphan)
            try Data().write(to: preserved)
            try await runtime.start(config: fixed, secrets: secrets, adminPassword: admin)
            try check(!manager.fileExists(atPath: orphan.path) && manager.fileExists(atPath: preserved.path),
                      "stale session cleanup removed the wrong files")
            try manager.removeItem(at: previous)
            let processes = try helperTree()
            try check(runtime.isRunning && runtime.ownsDashboardPort(), "unexpected Dashboard PID")
            try await checkLogin(ports.dashboard, admin)
            if crash {
                try FileHandle.standardOutput.write(contentsOf: JSONEncoder().encode(processes))
                kill(getpid(), SIGKILL)
                throw DesktopError("Could not interrupt the test owner.")
            }
            // Keep a separate stack live to catch cross-instance signals.
            try await checkOwnerCrash(resources, temp)
            try check(try helperTree() == processes, "owner crash affected another stack")
            for (requested, expected) in [(0, 1), (100, 25)] {
                let data = try await runtime.recentReplays(limit: requested)
                let replay = try JSONSerialization.jsonObject(with: data) as? [String: Any]
                try check(replay?["limit"] as? Int == expected, "replay limit mismatch")
            }
            let models = try await get(ports.gateway, "/v1/models", key)
            let names = (models["data"] as? [[String: Any]])?.compactMap { $0["id"] as? String } ?? []
            try check(names.contains(Client.desktop.alias), "missing desktop model")

            let before = try await version(ports.management, token)
            let pids = children()
            try await runtime.apply(config: automatic)
            let after = try await version(ports.management, token)
            try check(after > before && children() == pids, "hot reload must activate without restarting")
            let saved = try Data(contentsOf: config)
            try await refused("invalid update") { try await runtime.apply(config: Data("{}".utf8)) }
            try check(try Data(contentsOf: config) == saved && runtime.isRunning, "invalid update changed state")
            // Native upstream compilation rejects HTTPS with a literal IP only
            // after PUT has replaced the document. Exercise the real 503 path.
            let rejected = String(decoding: fixed, as: UTF8.self).replacingOccurrences(
                of: provider.baseURL, with: "https://127.0.0.1:\(sockets[4].port)/v1")
            try await refused("failed activation") { try await runtime.apply(config: Data(rejected.utf8)) }
            let status = try await get(ports.management, "/api/v1/config/hash", token)
            let rejection = status["last_rejection"] as? [String: Any]
            try check(rejection?["status"] as? String == "failed", "fixture did not reach activation")
            try check(try Data(contentsOf: config) == saved && runtime.isRunning, "failed activation lost prior state")
            _ = try await version(ports.management, token)
            try await runtime.apply(config: fixed)
            let edited = try Data(contentsOf: config) + Data("\n".utf8)
            try edited.write(to: config)
            try await refused("concurrent edit") { try await runtime.apply(config: automatic) }
            try check(try Data(contentsOf: config) == edited, "overwrote another writer's edit")
            await runtime.stop()
            await runtime.stop()
            try await checkExit(processes, "shutdown")
            try check(!runtime.isRunning && children().isEmpty, "shutdown left a helper running")
            try check(!runtime.ownsDashboardPort(), "Dashboard still appears reachable")
            try await refused("offline replay") { _ = try await runtime.recentReplays(limit: 3) }
            try checkState(temp, secrets: Array(secrets.values) + [admin])

            try await refused("failed startup") {
                try await runtime.start(config: Data("{}".utf8), secrets: secrets, adminPassword: admin)
            }
            try check(try Data(contentsOf: config) == edited && children().isEmpty, "failed startup lost previous state")
            let next = UUID().uuidString
            try await runtime.start(config: fixed, secrets: secrets, adminPassword: next)
            try await checkLogin(ports.dashboard, next)
            let restarted = try helperTree()
            guard let child = children().first, kill(child, SIGKILL) == 0 else { throw DesktopError("No child to interrupt.") }
            try await checkExit(restarted, "helper crash")
            try check(!runtime.isRunning && children().isEmpty, "unexpected exit left a sibling running")
            await runtime.stop()
            try checkState(temp, secrets: Array(secrets.values) + [next])
            print("PASS desktop ownership, authentication, activation, stale writes, restart, shutdown and owner crash")
        } catch {
            await runtime.stop()
            throw error
        }
    }

    private static func check(_ result: Bool, _ name: String) throws {
        if !result { throw DesktopError(name) }
    }

    private static func refused(_ scenario: String, _ operation: () async throws -> Void) async throws {
        do { try await operation() } catch { return }
        throw DesktopError("Unexpected success: " + scenario)
    }

    private static func checkOwnerCrash(_ resources: URL, _ temp: URL) async throws {
        let owner = Process()
        let report = Pipe()
        owner.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        owner.arguments = [resources.path, "--crash-on-ready", temp.path]
        owner.standardOutput = report
        try owner.run()
        owner.waitUntilExit()
        try check(owner.terminationReason == .uncaughtSignal && owner.terminationStatus == SIGKILL, "owner did not crash")
        let data = try report.fileHandleForReading.readToEnd() ?? Data()
        try await checkExit(JSONDecoder().decode(Set<pid_t>.self, from: data), "owner crash")
    }

    private static func checkExit(_ processes: Set<pid_t>, _ scenario: String) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        while processes.contains(where: { getpgid($0) >= 0 }) {
            try check(ContinuousClock.now < deadline, scenario + " left a helper or lifetime reader running")
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private static func helperTree() throws -> Set<pid_t> {
        let helpers = children()
        try check(helpers.count == 2, "both helpers must be running")
        var processes = helpers
        for helper in helpers {
            let readers = children(helper)
            try check(getpgid(helper) == helper && readers.count == 1 && readers.allSatisfy { getpgid($0) == helper },
                      "missing isolated lifetime reader")
            processes.formUnion(readers)
        }
        return processes
    }

    private static func children(_ parent: pid_t = getpid()) -> Set<pid_t> {
        var list = [pid_t](repeating: 0, count: 8)
        let count = list.withUnsafeMutableBytes { proc_listchildpids(parent, $0.baseAddress, Int32($0.count)) }
        return Set(list.prefix(max(0, Int(count))).filter { $0 > 1 })
    }

    private static func checkState(_ state: URL, secrets: [String]) throws {
        for name in ["config.yaml", "router.log", "dashboard.log"] {
            let path = state.appendingPathComponent(name)
            let attrs = try manager.attributesOfItem(atPath: path.path)
            try check(attrs[.posixPermissions] as? Int == 0o600, "private mode missing on " + name)
            let data = try Data(contentsOf: path)
            try check(secrets.allSatisfy { data.range(of: Data($0.utf8)) == nil }, "credential in " + name)
        }
        let names = try manager.contentsOfDirectory(atPath: state.path)
        try check(!names.contains { $0.hasPrefix("auth-") }, "ephemeral auth state remains")
    }

    private static func get(_ port: Int, _ path: String, _ bearer: String) async throws -> [String: Any] {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!, timeoutInterval: 3)
        request.setValue("Bearer " + bearer, forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession(configuration: .ephemeral).data(for: request)
        try check((response as? HTTPURLResponse)?.statusCode == 200, "request failed: " + path)
        return try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
    }

    private static func version(_ port: Int, _ token: String) async throws -> Int {
        let status = try await get(port, "/api/v1/config/hash", token)
        guard let version = status["active_version"] as? Int, let source = status["source_config_hash"] as? String,
              status["activation_status"] as? String == "active", status["active_runtime_hash"] as? String == source else {
            throw DesktopError("No active configuration")
        }
        return version
    }

    private static func checkLogin(_ port: Int, _ admin: String) async throws {
        let origin = "http://127.0.0.1:\(port)"
        var request = URLRequest(url: URL(string: origin + "/api/auth/login")!, timeoutInterval: 5)
        request.httpMethod = "POST"
        request.setValue(origin, forHTTPHeaderField: "Origin")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["email": "admin@desktop.invalid", "password": admin])
        let (_, response) = try await URLSession(configuration: .ephemeral).data(for: request)
        try check((response as? HTTPURLResponse)?.statusCode == 200, "private Dashboard login failed")
    }
}
