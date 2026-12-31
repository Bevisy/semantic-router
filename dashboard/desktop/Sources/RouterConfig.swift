import CryptoKit
import Foundation

/// Builds the Router's canonical v0.5 document. The desktop owns the public
/// aliases. Neither a provider's model identifier nor its name is a route.
enum RouterConfig {
    private typealias Object = [String: Any]
    private static let loopback = "127.0.0.1"
    private static let decisionTimeout = 15_000

    static func validateInactive(_ settings: DesktopSettings, ports: Ports) throws {
        _ = try Catalog(settings.providers, reserved: [ports.gateway, ports.management, ports.dashboard, ports.metrics])
    }

    // Replays and tool continuations must survive renames and reordering.
    // Include the provider UUID even when two providers serve the same ID.
    static func internalName(_ ref: ModelRef) -> String {
        let slug = ref.model.lowercased().split {
            !$0.isASCII || !($0.isLetter || $0.isNumber)
        }.joined(separator: "-").prefix(28)
        let suffix = SHA256.hash(data: Data(ref.id.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return "\(slug.isEmpty ? "model" : String(slug))-\(suffix)"
    }

    static func render(_ settings: DesktopSettings, ports: Ports) throws -> Data {
        let listeners = [ports.gateway, ports.management, ports.dashboard, ports.metrics]
        let reserved = Set(listeners)
        guard reserved.count == listeners.count, reserved.allSatisfy({ (1...65535).contains($0) }) else {
            throw DesktopError("网关、管理接口、控制台和监控端口须各不相同，范围为 1 至 65535。")
        }

        let catalog = try Catalog(settings.providers, reserved: reserved)
        for selected in [settings.standard, settings.advanced].compactMap({ $0 }) {
            _ = try catalog.name(of: selected)
        }
        var global = globals(ports)
        if settings.usesDecision {
            guard let standard = settings.standard, let advanced = settings.advanced, standard != advanced else {
                throw DesktopError("请为自动路由选择两个不同的已启用模型，分别用作标准模型和高级模型。")
            }
            try validateEndpoint(settings.decisionEndpoint, reserved: reserved, decision: true)
            try validateModel(settings.decisionModel, label: "决策模型 ID")
            global["model_catalog"] = decisionCatalog(settings)
        }

        var recipes: [Object] = []
        var entrypoints: [Object] = []
        var defaultModel = ""
        for client in Client.allCases {
            let target: String
            var recipe: Object = ["name": client.rawValue, "strategy": "priority"]
            switch settings.route(for: client) {
            case .fixed(let ref):
                target = try catalog.name(of: ref)
                recipe["decisions"] = [decision("fixed", model: target)]
            case .automatic:
                target = try catalog.name(of: settings.standard)
                let advanced = try catalog.name(of: settings.advanced)
                recipe["signals"] = ["systemone": [tierSignal()]]
                recipe["decisions"] = [
                    decision("advanced", model: advanced, whenAdvanced: true),
                    decision("standard", model: target),
                ]
            case nil:
                throw DesktopError("请添加并启用至少一个服务商，然后选择模型。")
            }
            if client == .desktop { defaultModel = target }
            recipes.append(recipe)
            entrypoints.append([
                "model_names": [client.alias], "recipe": client.rawValue, "default": client == .desktop,
            ])
        }

        let apis = Dictionary(uniqueKeysWithValues: ProviderAPI.allCases.map {
            ($0.rawValue, ["models": Client.allCases.map(\.alias)])
        })
        let listener: Object = [
            "name": "desktop", "address": loopback, "port": ports.gateway,
            "timeout": "300s", "api_keys": ["${VSR_DESKTOP_GATEWAY_KEY}"], "apis": apis,
        ]
        let document: Object = [
            "version": "v0.5", "listeners": [listener],
            "providers": ["defaults": ["model": defaultModel], "models": catalog.models],
            "entrypoints": entrypoints, "recipes": recipes, "global": global,
        ]
        return try JSONSerialization.data(withJSONObject: document, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    private struct Catalog {
        var models: [Object] = []
        private var names: [ModelRef: String] = [:]

        init(_ providers: [Provider], reserved: Set<Int>) throws {
            var ids = Set<UUID>()
            var labels = Set<String>()
            var aliases = Set<String>()
            for provider in providers {
                let label = provider.name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !label.isEmpty, !label.contains("$"), provider.name.rangeOfCharacter(from: .controlCharacters) == nil else {
                    throw DesktopError("服务商名称不能为空，也不能包含 $ 或控制字符。")
                }
                guard labels.insert(label.lowercased()).inserted else {
                    throw DesktopError("服务商名称重复，请换一个名称。")
                }
                guard ids.insert(provider.id).inserted else {
                    throw DesktopError("服务商标识重复，请重新添加该服务商。")
                }
                try validateEndpoint(provider.baseURL, reserved: reserved)
                guard !provider.models.isEmpty, Set(provider.models).count == provider.models.count else {
                    throw DesktopError("每个服务商至少需要一个模型，同一服务商下的模型 ID 不能重复。")
                }
                for model in provider.models {
                    try validateModel(model)
                    guard provider.enabled else { continue }
                    let ref = ModelRef(provider: provider.id, model: model)
                    let name = internalName(ref)
                    guard aliases.insert(name).inserted else {
                        throw DesktopError("模型的内部标识重复，请检查服务商与模型 ID。")
                    }
                    names[ref] = name
                    var backend: Object = [
                        "name": name, "endpoint": provider.baseURL, "weight": 1,
                        "provider": provider.api == .messages ? "anthropic-compatible" : "openai-compatible",
                    ]
                    if provider.requiresKey { backend["auth"] = ["api_key_env": provider.keyVariable] }
                    models.append([
                        "name": name, "display_name": "\(label) · \(model)",
                        "provider_model_id": model, "api_format": provider.api.rawValue,
                        "backend_refs": [backend],
                    ])
                }
            }
        }

        func name(of ref: ModelRef?) throws -> String {
            guard let ref, let name = names[ref] else {
                throw DesktopError("所选模型已删除或所属服务商已停用，请重新选择。")
            }
            return name
        }
    }

    // The YAML loader expands environment variables even in JSON scalars.
    // Reject variable references before any user-controlled value reaches it.
    private static func validateModel(_ model: String, label: String = "模型 ID") throws {
        guard !model.isEmpty, !model.contains(where: { "$,，".contains($0) || $0.isWhitespace }),
              model.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw DesktopError("\(label) 不能为空，也不能包含空格、逗号、$ 或控制字符。")
        }
    }

    private static func validateEndpoint(_ endpoint: String, reserved: Set<Int>, decision: Bool = false) throws {
        let label = decision ? "决策服务地址" : "API 基础地址"
        let error = DesktopError("请检查\(label)，地址应完整且不含凭据、变量、查询参数或片段。")
        guard !endpoint.contains(where: { "%$\\".contains($0) }),
              let url = URLComponents(string: endpoint, encodingInvalidCharacters: false),
              let scheme = url.scheme, let host = url.host?.lowercased(), !host.isEmpty,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              !url.path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }),
              endpoint.dropLast(url.path.count).lowercased() == "\(scheme)://\(host)" + (url.port.map { ":\($0)" } ?? "")
        else { throw error }
        let local = [loopback, "localhost", "[::1]"].contains(host)
        guard scheme == "https" || (scheme == "http" && local) else {
            throw DesktopError("\(label)须使用 HTTPS，仅本机回环地址可使用 HTTP。")
        }
        // The standalone upstream compiler requires a DNS identity for TLS.
        if !decision && scheme == "https" && !isDNSName(host) {
            throw DesktopError("HTTPS 模型服务须使用有效的域名，不能直接填写 IP 地址。")
        }
        let port = url.port ?? (scheme == "https" ? 443 : 80)
        guard (1...65535).contains(port) else { throw error }
        if local && reserved.contains(port) {
            throw DesktopError("\(label)不能指向桌面应用自身的端口，请填写上游服务端口。")
        }
        let path = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let operations = ["/chat/completions", "/responses", "/messages", "/models"]
        if !decision && operations.contains(where: "/\(path)".hasSuffix) {
            throw DesktopError("请填写 API 基础地址，例如 https://api.example.com/v1。")
        }
    }

    private static func isDNSName(_ host: String) -> Bool {
        guard host.utf8.count <= 253, !host.allSatisfy({ $0.isNumber || $0 == "." }) else { return false }
        return host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
            (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-" &&
                label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
        }
    }

    private static func decision(_ name: String, model: String, whenAdvanced: Bool = false) -> Object {
        var rules: Object = ["operator": "AND", "conditions": []]
        if whenAdvanced {
            rules["on_unknown"] = "no_match"
            rules["conditions"] = [["type": "systemone", "name": "tier", "label": "advanced"]]
        }
        return ["name": name, "priority": whenAdvanced ? 100 : 1, "rules": rules, "modelRefs": [["model": model]]]
    }

    private static func tierSignal() -> Object {
        [
            "name": "tier", "deployment": "hosted", "timeout_ms": decisionTimeout,
            "input": ["max_state_bytes": 4096],
            "question": [
                "type": "choice",
                "instructions": "Which level of reasoning does the current user request need?",
                "choices": [
                    ["key": "standard", "description": "Routine requests, straightforward questions or small edits."],
                    ["key": "advanced", "description": "Hard or multi-step reasoning, planning, architecture, design or review."],
                ],
            ],
        ]
    }

    private static func decisionCatalog(_ settings: DesktopSettings) -> Object {
        var hosted: Object = [
            "provider": "systemone", "schema": "systemone/0.2", "model": settings.decisionModel,
            "endpoint": settings.decisionEndpoint, "timeout_ms": decisionTimeout,
        ]
        if settings.decisionRequiresKey { hosted["auth"] = ["api_key_env": "VSR_APP_KEY"] }
        return [
            "deployments": ["hosted": hosted], "signal_timeout_ms": decisionTimeout + 1000,
            "system": ["decision_model": ["deployment": "hosted"]],
        ]
    }

    private static func globals(_ ports: Ports) -> Object {
        let management: Object = [
            "bind_address": loopback, "port": ports.management, "remote_exposure": false,
            "auth": ["mode": "bearer", "tokens": [["env": "VLLM_SR_DASHBOARD_RECIPE_TOKEN", "role": "admin"]]],
        ]
        let replay: Object = [
            "enabled": true, "max_records": 500, "prompt_capture": "none",
            "capture_session_name": false, "capture_tool_names": false, "capture_tool_results": false,
            "capture_request_body": false, "capture_response_body": false,
        ]
        let learning: Object = [
            "enabled": true, "adaptation": ["enabled": false],
            "protection": ["enabled": true, "hold_decision_on_tool_turns": true],
        ]
        return [
            "router": [
                "entrypoints_only": true, "list_backend_models": false, "learning": learning,
            ],
            "services": [
                "management_api": management, "router_replay": ["store_backend": "memory"],
                "response_api": ["enabled": true, "store_backend": "memory", "ttl_seconds": 1800, "max_responses": 256],
                "observability": [
                    "tracing": ["enabled": false], "profiling": ["enabled": false], "metrics": ["enabled": true],
                ],
            ],
            "plugins": [["type": "router_replay", "configuration": replay]],
        ]
    }
}
