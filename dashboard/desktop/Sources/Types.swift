import Foundation

enum ProviderAPI: String, Codable, CaseIterable {
    case chat = "chat_completions"
    case responses
    case messages
}

struct Provider: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var baseURL: String
    var api: ProviderAPI = .chat
    var models: [String]
    var enabled = true
    var requiresKey = false
    var keyVariable: String { "VSR_PROVIDER_" + id.uuidString.replacingOccurrences(of: "-", with: "") }
}

struct ModelRef: Codable, Hashable, Identifiable {
    var provider: UUID
    var model: String
    var id: String { provider.uuidString + "/" + model }
}

enum Route: Codable, Hashable {
    case fixed(ModelRef)
    case automatic
}

enum Client: String, CaseIterable, Codable {
    case desktop, codex, claude, pi
    var alias: String { "vsr/" + rawValue }
}

struct DesktopSettings: Codable, Equatable {
    var providers: [Provider] = []
    var routes: [Client: Route] = [:]
    var standard: ModelRef?
    var advanced: ModelRef?
    var decisionEndpoint = "https://app.vllm-sr.ai/v1/systemone"
    var decisionModel = "vllm-sr/mobius-1"
    var decisionRequiresKey = true
    var startOnOpen = false
    var models: [ModelRef] {
        providers.filter(\.enabled).flatMap { provider in
            provider.models.map { ModelRef(provider: provider.id, model: $0) }
        }
    }
    func route(for client: Client) -> Route? {
        routes[client] ?? routes[.desktop] ?? models.first.map(Route.fixed)
    }
    var usesDecision: Bool { Client.allCases.contains { route(for: $0) == .automatic } }
    var decisionReady: Bool {
        guard let standard, let advanced else { return false }
        return standard != advanced && models.contains(standard) && models.contains(advanced)
    }

    func label(for ref: ModelRef) -> String {
        guard let provider = providers.first(where: { $0.id == ref.provider }) else { return ref.model }
        return provider.name + " · " + ref.model
    }

    mutating func replaceProviders(_ next: [Provider]) throws {
        var candidate = self
        candidate.providers = next
        let available = Set(candidate.models)
        if available.isEmpty {
            candidate.routes = [:]
        } else {
            for client in Client.allCases {
                if case let .fixed(ref) = route(for: client), !available.contains(ref) {
                    throw DesktopError("先为 \(client.alias) 切换到其他模型，再移除当前模型。")
                }
            }
            if usesDecision && [standard, advanced].contains(where: { $0.map(available.contains) != true }) {
                throw DesktopError("请先更新智能路由的模型。")
            }
            candidate.routes[.desktop] = route(for: .desktop) ?? candidate.route(for: .desktop)
        }
        if let standard, !available.contains(standard) { candidate.standard = nil }
        if let advanced, !available.contains(advanced) { candidate.advanced = nil }
        self = candidate
    }
}

struct Ports: Codable, Equatable {
    var gateway = 8899
    var management = 18891
    var dashboard = 18892
    var metrics = 18893
}

struct DesktopError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
