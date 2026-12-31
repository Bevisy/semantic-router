import Foundation

@main @MainActor
struct ControllerChecks {
    static func main() async throws {
        let files = FileManager.default
        let temp = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: temp) }
        let sockets = try (0..<5).map { _ in try Reservation(listening: false) }
        let ports = Ports(gateway: sockets[0].port, management: sockets[1].port,
                          dashboard: sockets[2].port, metrics: sockets[3].port)
        let state = temp.appendingPathComponent("State")
        let storage = try DesktopStorage(directory: state)
        var initial = DesktopSettings()
        initial.decisionEndpoint = "http://127.0.0.1:\(sockets[4].port)/v1/systemone"
        initial.decisionRequiresKey = false
        try storage.save(initial)
        let model = try DesktopModel(resources: URL(fileURLWithPath: CommandLine.arguments[1]), state: state,
                                     codexHome: temp.appendingPathComponent(".codex"), ports: ports)
        sockets.prefix(4).forEach { $0.release() }
        do {
            try await check(model, baseURL: "http://127.0.0.1:\(sockets[4].port)/v1")
        } catch {
            await model.shutdown()
            throw error
        }
        await model.shutdown()
        precondition(model.phase == .stopped && !model.runtime.isRunning)
        print("PASS independent clients, routing, persistence, rollback, last provider shutdown")
    }

    static func check(_ model: DesktopModel, baseURL: String) async throws {
        await model.toggleGateway()
        precondition(model.phase == .failed && model.problem != nil)
        let provider = Provider(name: "test", baseURL: baseURL, models: ["light", "heavy"])
        try await model.saveProvider(provider, key: nil)
        let standard = model.settings.models[0]
        let advanced = model.settings.models[1]
        try await model.setStartOnOpen(true)
        await model.toggleGateway()
        precondition(model.running && model.problem == nil)
        let session = model.adminPassword
        await model.refresh()
        precondition(model.history?.total == 0)
        model.setClient(.codex, connected: true)
        model.setClient(.claude, connected: true)
        precondition(model.codexConnected && model.claudeConnected)
        try await model.select(.fixed(advanced), for: .codex)
        try await model.configureDecision(standard: standard, advanced: advanced, newKey: "", activate: true)
        precondition(model.running && model.adminPassword == session)
        precondition(model.settings.route(for: .codex) == .fixed(advanced))
        precondition(model.settings.route(for: .claude) == .automatic)
        try await model.select(nil, for: .codex)
        precondition(model.settings.route(for: .codex) == .automatic)
        do {
            try await model.clearDecision()
            preconditionFailure("Removed a decision model while it was in use")
        } catch is DesktopError {}
        try await model.select(.fixed(standard), for: .desktop)
        try await model.clearDecision()
        precondition(model.adminPassword == session && !model.settings.usesDecision)
        if CommandLine.arguments.contains("--keychain") {
            try await checkVault(model, provider)
        }
        let persisted = try model.storage.read()
        precondition(persisted == model.settings && persisted.startOnOpen)
        try await model.setEnabled(provider, enabled: false)
        precondition(model.phase == .stopped && !model.runtime.isRunning && model.settings.models.isEmpty)
        try await model.removeProvider(provider)
        precondition(model.settings.providers.isEmpty)
        model.setClient(.claude, connected: false)
        model.setClient(.codex, connected: false)
        precondition(!model.codexConnected && !model.claudeConnected)
    }

    private static func checkVault(_ model: DesktopModel, _ original: Provider) async throws {
        var provider = original
        provider.requiresKey = true
        let item = model.providerKey(provider)
        defer { try? item.set(nil) }
        let key = DesktopStorage.token()
        let session = model.adminPassword
        try await model.saveProvider(provider, key: key)
        precondition(model.running && model.adminPassword != session)
        let settings = model.storage.directory.appendingPathComponent("settings.json")
        let serialized = try Data(contentsOf: settings)
        precondition(!serialized.contains(Data(key.utf8)))
        let files = FileManager.default
        try files.removeItem(at: settings)
        try files.createDirectory(at: settings, withIntermediateDirectories: false)
        do {
            try await model.saveProvider(provider, key: DesktopStorage.token())
            preconditionFailure("A failed settings write must undo a key change")
        } catch {}
        let restored = try item.read()
        precondition(model.running && restored == key)
        try files.removeItem(at: settings)
        try await model.saveProvider(original, key: nil)
        let cleared = try item.read()
        precondition(cleared == nil && model.running)
        print("PASS temporary Keychain rotation, failure recovery and removal")
    }
}
