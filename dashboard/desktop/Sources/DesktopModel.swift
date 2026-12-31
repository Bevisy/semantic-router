import Combine
import CryptoKit
import Foundation

enum GatewayPhase: String {
    case stopped = "已停止"
    case starting = "正在启动"
    case running = "运行中"
    case applying = "正在应用"
    case stopping = "正在停止"
    case failed = "启动失败"

    var busy: Bool { self == .starting || self == .applying || self == .stopping }
}

struct RouteHistory: Decodable, Equatable {
    struct Entry: Decodable, Identifiable, Equatable {
        private struct Diagnostics: Decodable, Equatable {
            let signal_errors: [String: String]?
            let applied_unknown_policies: [String: String]?
        }

        let id: String
        let timestamp: String
        let original_model: String?
        let selected_model: String?
        let decision: String?
        private let route_diagnostics: Diagnostics?
        private let response_status: Int?
        private let lifecycle_state: String?

        var fallbackReason: String? {
            guard decision == "standard", let diagnostics = route_diagnostics else { return nil }
            let error = diagnostics.signal_errors?["systemone:tier"]
            if error == "systemone_unavailable" {
                return "MOBIUS-1 决策服务不可用，已使用标准模型。"
            }
            if error?.isEmpty == false || diagnostics.applied_unknown_policies?["advanced"] == "no_match" {
                return "决策服务未能判断任务难度，已使用标准模型。"
            }
            return nil
        }

        var failureLabel: String? {
            if let status = response_status, (400...599).contains(status) {
                return "请求失败 · HTTP \(status)"
            }
            return lifecycle_state == "failed" ? "请求失败" : nil
        }
    }
    let total: Int
    let data: [Entry]
}

@MainActor
final class DesktopModel: ObservableObject {
    let storage: DesktopStorage
    let ports: Ports
    let bridge: AgentBridge
    let runtime: RouterRuntime
    @Published private(set) var settings: DesktopSettings
    @Published private(set) var phase = GatewayPhase.stopped
    @Published private(set) var codexConnected = false
    @Published private(set) var claudeConnected = false
    @Published private(set) var piConnected = false
    @Published private(set) var history: RouteHistory?
    @Published var problem: String?

    private(set) var adminPassword = ""
    private var runningKeys: SHA256.Digest?
    private var quitting = false

    init(resources: URL, state: URL, codexHome: URL, ports: Ports = Ports()) throws {
        self.ports = ports
        storage = try DesktopStorage(directory: state)
        settings = try storage.read()
        bridge = AgentBridge(home: codexHome, state: state, port: ports.gateway)
        runtime = RouterRuntime(resources: resources, state: state, ports: ports)
        refreshClients()
    }

    var gateway: String { "http://127.0.0.1:\(ports.gateway)/v1" }
    var running: Bool { phase == .running || (phase == .applying && runtime.isRunning) }

    func refreshClients() {
        codexConnected = bridge.connected
        claudeConnected = bridge.claudeConnected
        piConnected = bridge.piConnected
    }

    func setClient(_ client: Client, connected: Bool) {
        guard !phase.busy, !quitting else { return }
        defer { refreshClients() }
        do {
            problem = nil
            if connected { _ = try storage.gatewayKey() }
            switch (client, connected) {
            case (.codex, true): try bridge.connect()
            case (.codex, false): try bridge.disconnect()
            case (.claude, true): _ = try bridge.installClaudeLauncher()
            case (.claude, false): try bridge.removeClaudeLauncher()
            case (.pi, true): _ = try bridge.installPiLauncher()
            case (.pi, false): try bridge.removePiLauncher()
            case (.desktop, _): break
            }
        } catch {
            problem = error.localizedDescription
        }
    }

    func toggleGateway() async {
        guard !phase.busy, !quitting else { return }
        problem = nil
        if running {
            phase = .stopping
            await stopServices()
            phase = .stopped
            return
        }
        phase = .starting
        do {
            let config = try RouterConfig.render(settings, ports: ports)
            try await launch(config, secrets: credentials(settings))
            phase = .running
        } catch {
            phase = .failed
            problem = Self.message(error)
        }
    }

    func shutdown() async {
        quitting = true
        while phase.busy { try? await Task.sleep(for: .milliseconds(50)) }
        phase = .stopping
        await stopServices()
        phase = .stopped
    }

    func refresh() async {
        guard phase == .running else { return }
        guard runtime.isRunning else {
            phase = .stopping
            await stopServices()
            phase = .stopped
            problem = "本地服务意外停止，请检查日志后重新启动。"
            return
        }
        let session = adminPassword
        let response = try? await runtime.recentReplays(limit: 5)
        guard phase == .running, session == adminPassword else { return }
        let recent = response.flatMap { try? JSONDecoder().decode(RouteHistory.self, from: $0) }
        if recent != history { history = recent }
    }

    func providerKey(_ provider: Provider) -> Credential {
        storage.vault(for: provider.keyVariable, endpoint: provider.baseURL)
    }

    var decisionKey: Credential {
        storage.vault(for: "VSR_APP_KEY", endpoint: settings.decisionEndpoint)
    }

    func saveProvider(_ provider: Provider, key: String?) async throws {
        var providers = settings.providers
        let previous = providers.first { $0.id == provider.id }
        if let index = providers.firstIndex(where: { $0.id == provider.id }) {
            providers[index] = provider
        } else {
            providers.append(provider)
        }
        var next = settings
        try next.replaceProviders(providers)
        var edits: [KeyEdit] = []
        if let previous, previous.requiresKey, !provider.requiresKey || previous.baseURL != provider.baseURL {
            edits.append(KeyEdit(item: providerKey(previous), value: nil))
        }
        if provider.requiresKey {
            guard let key, !key.isEmpty else { throw DesktopError("请填写服务商的 API 密钥。") }
            edits.append(KeyEdit(item: providerKey(provider), value: key))
        }
        try await update(next, edits: edits)
    }

    func removeProvider(_ provider: Provider) async throws {
        var next = settings
        try next.replaceProviders(next.providers.filter { $0.id != provider.id })
        let edits = provider.requiresKey ? [KeyEdit(item: providerKey(provider), value: nil)] : []
        try await update(next, edits: edits)
    }

    func setEnabled(_ provider: Provider, enabled: Bool) async throws {
        var next = settings
        var providers = next.providers
        guard let index = providers.firstIndex(where: { $0.id == provider.id }) else { return }
        providers[index].enabled = enabled
        try next.replaceProviders(providers)
        try await update(next)
    }

    func setStartOnOpen(_ enabled: Bool) async throws {
        var next = settings
        next.startOnOpen = enabled
        try await update(next)
    }

    func select(_ route: Route?, for client: Client) async throws {
        var next = settings
        next.routes[client] = route
        try await update(next)
    }

    func configureDecision(standard: ModelRef, advanced: ModelRef, newKey: String, activate: Bool) async throws {
        var next = settings
        next.standard = standard
        next.advanced = advanced
        guard next.decisionReady else { throw DesktopError("请为标准和高级任务选择不同的可用模型。") }
        if activate { next.routes[.desktop] = .automatic }
        var edits: [KeyEdit] = []
        let key = newKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !key.isEmpty {
            guard key.utf8.allSatisfy({ (33...126).contains($0) }) else { throw DesktopError("请检查密钥，不能包含空格或换行。") }
            edits.append(KeyEdit(item: decisionKey, value: key))
        } else if next.decisionRequiresKey, try decisionKey.read()?.isEmpty != false {
            throw DesktopError("请填写决策服务的 API 密钥。")
        }
        try await update(next, edits: edits)
    }

    func clearDecision() async throws {
        guard !settings.usesDecision else { throw DesktopError("请先将使用智能路由的客户端切换为固定模型。") }
        var next = settings
        next.standard = nil
        next.advanced = nil
        try await update(next, edits: [KeyEdit(item: decisionKey, value: nil)])
    }

    func perform(_ action: @escaping @MainActor () async throws -> Void) {
        Task {
            do { try await action() }
            catch { problem = Self.message(error) }
        }
    }

    static func message(_ error: Error) -> String {
        (error as? DesktopError)?.message ?? "操作失败，请检查本地配置、数据目录和服务日志。"
    }

    private func credentials(_ candidate: DesktopSettings) throws -> [String: String] {
        var secrets = ["VSR_DESKTOP_GATEWAY_KEY": try storage.gatewayKey()]
        for provider in candidate.providers where provider.enabled && provider.requiresKey {
            guard let key = try providerKey(provider).read(), !key.isEmpty else {
                throw DesktopError("无法取得服务商密钥，请编辑服务商并重新保存。")
            }
            secrets[provider.keyVariable] = key
        }
        if candidate.decisionReady && candidate.decisionRequiresKey {
            if let key = try decisionKey.read(), !key.isEmpty {
                secrets["VSR_APP_KEY"] = key
            } else if candidate.usesDecision {
                throw DesktopError("请先在智能路由中保存决策服务密钥。")
            }
        }
        return secrets
    }

    private func digest(_ secrets: [String: String]) throws -> SHA256.Digest {
        SHA256.hash(data: try JSONSerialization.data(withJSONObject: secrets, options: .sortedKeys))
    }

    private func launch(_ config: Data, secrets: [String: String]) async throws {
        let digest = try digest(secrets)
        var environment = secrets
        environment["VLLM_SR_DASHBOARD_RECIPE_TOKEN"] = DesktopStorage.token()
        let password = DesktopStorage.token()
        try await runtime.start(config: config, secrets: environment, adminPassword: password)
        adminPassword = password
        runningKeys = digest
    }

    private func stopServices() async {
        adminPassword = ""
        runningKeys = nil
        history = nil
        await runtime.stop()
    }

    private struct KeyEdit {
        let item: Credential
        let value: String?
    }

    private func update(_ next: DesktopSettings, edits: [KeyEdit] = []) async throws {
        guard !phase.busy, !quitting else { throw DesktopError("请等当前操作完成后再修改。") }
        let wasRunning = running
        phase = .applying
        problem = nil
        var undo: [KeyEdit] = []
        var changedRuntime = false
        do {
            let config: Data?
            if next.models.isEmpty {
                try RouterConfig.validateInactive(next, ports: ports)
                config = nil
            } else {
                config = try RouterConfig.render(next, ports: ports)
            }
            for edit in edits {
                let previous = try edit.item.read()
                if previous == edit.value { continue }
                try edit.item.set(edit.value)
                undo.append(KeyEdit(item: edit.item, value: previous))
            }
            if wasRunning {
                if let config {
                    let secrets = try credentials(next)
                    if try digest(secrets) != runningKeys {
                        changedRuntime = true
                        await stopServices()
                        try await launch(config, secrets: secrets)
                    } else if try config != RouterConfig.render(settings, ports: ports) {
                        try await runtime.apply(config: config)
                        changedRuntime = true
                    }
                } else {
                    changedRuntime = true
                    await stopServices()
                }
            }
            try storage.save(next)
            settings = next
            phase = runtime.isRunning ? .running : .stopped
        } catch {
            var restored = true
            for edit in undo.reversed() {
                do { try edit.item.set(edit.value) }
                catch { restored = false }
            }
            if changedRuntime || !restored {
                await stopServices()
                if restored && wasRunning {
                    do {
                        try await launch(RouterConfig.render(settings, ports: ports), secrets: credentials(settings))
                    } catch { restored = false }
                }
            }
            phase = runtime.isRunning ? .running : .stopped
            if !restored { throw DesktopError("未能恢复原设置，网关已停止。请检查钥匙串和本地服务日志。") }
            throw error
        }
    }
}
