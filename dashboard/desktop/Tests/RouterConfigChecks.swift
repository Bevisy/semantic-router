import Foundation

/// Run alone for renderer checks. An optional Router binary path also checks
/// each positive fixture with the same loader used by standalone startup.
@main
struct RouterConfigChecks {
    private typealias Object = [String: Any]
    private static let ports = Ports(gateway: 39111, management: 39112, dashboard: 39113, metrics: 39114)

    static func main() throws {
        let fast = Provider(name: "First", baseURL: "http://127.0.0.1:39115/v1", models: ["vendor/fast:1"])
        let deep = Provider(name: "Second", baseURL: "https://second.example.invalid/v1", api: .responses,
                            models: ["vendor/fast:1", "vendor/deep"], requiresKey: true)
        let other = Provider(name: "Third", baseURL: "http://localhost:39116", api: .messages,
                             models: ["third"], requiresKey: true)
        let disabled = Provider(name: "Offline", baseURL: "https://disabled.example.invalid/v1",
                                models: ["disabled"], enabled: false, requiresKey: true)
        var settings = DesktopSettings(providers: [fast, deep, other, disabled])
        let models = settings.models
        let names = models.map(RouterConfig.internalName)
        precondition(names.count == 4 && Set(names).count == 4)

        let first = try render(settings)
        checkListener(first)
        let providers = first["providers"] as! Object
        let entries = providers["models"] as! [Object]
        precondition(entries.map { $0["provider_model_id"] as! String } == models.map(\.model))
        precondition(entries.map { $0["name"] as! String } == names)
        precondition(entries.map { $0["api_format"] as! String } == ["chat_completions", "responses", "responses", "messages"])
        for (entry, provider) in zip(entries, [fast, deep, deep, other]) {
            let backend = (entry["backend_refs"] as! [Object])[0]
            precondition(backend["endpoint"] as? String == provider.baseURL)
            let key = (backend["auth"] as? Object)?["api_key_env"] as? String
            precondition(key == (provider.requiresKey ? provider.keyVariable : nil))
        }
        for recipe in first["recipes"] as! [Object] {
            precondition(recipe["signals"] == nil && targets(recipe) == [names[0]])
        }

        settings.routes = [.desktop: .fixed(models[2]), .claude: .fixed(models[3])]
        settings.providers[1].name = "Renamed"
        settings.providers[1].models.reverse()
        settings.providers.reverse()
        let fixed = try render(settings)
        let fixedRecipes = fixed["recipes"] as! [Object]
        precondition(fixedRecipes.count == Client.allCases.count)
        for recipe in fixedRecipes {
            let selected = (recipe["name"] as? String) == Client.claude.rawValue ? names[3] : names[2]
            precondition(targets(recipe) == [selected])
        }
        precondition((fixed["global"] as! Object)["model_catalog"] == nil)

        settings.standard = models[0]
        settings.advanced = models[2]
        settings.routes[.desktop] = .automatic
        settings.decisionEndpoint = "http://127.0.0.1:39117/v1/systemone"
        let mixed = try render(settings)
        let recipes = mixed["recipes"] as! [Object]
        precondition(Set(recipes.compactMap { $0["name"] as? String }) == Set(Client.allCases.map(\.rawValue)))
        for recipe in recipes {
            if recipe["name"] as? String == Client.claude.rawValue {
                precondition(recipe["signals"] == nil && targets(recipe) == [names[3]])
                continue
            }
            precondition(targets(recipe) == [names[2], names[0]])
            let signals = (recipe["signals"] as! Object)["systemone"] as! [Object]
            precondition(signals.count == 1 && signals[0]["deployment"] as? String == "hosted")
            precondition((signals[0]["input"] as? [String: Int]) == ["max_state_bytes": 4096])
            let question = signals[0]["question"] as! Object
            precondition(question["type"] as? String == "choice")
            precondition((question["choices"] as! [Object]).map { $0["key"] as! String } == ["standard", "advanced"])
            let rules = (recipe["decisions"] as! [Object]).map { $0["rules"] as! Object }
            precondition(rules[0]["on_unknown"] as? String == "no_match")
            precondition((rules[0]["conditions"] as! [[String: String]]) == [
                ["type": "systemone", "name": "tier", "label": "advanced"],
            ])
            precondition((rules[1]["conditions"] as! [Object]).isEmpty)
        }
        let catalog = (mixed["global"] as! Object)["model_catalog"] as! Object
        let hosted = (catalog["deployments"] as! Object)["hosted"] as! Object
        precondition(hosted["provider"] as? String == "systemone" && hosted["schema"] as? String == "systemone/0.2")
        precondition(hosted["endpoint"] as? String == settings.decisionEndpoint)
        precondition(hosted["model"] as? String == settings.decisionModel)
        precondition(hosted["auth"] as? [String: String] == ["api_key_env": "VSR_APP_KEY"])
        precondition(hosted["timeout_ms"] as? Int == 15000 && catalog["signal_timeout_ms"] as? Int == 16000)
        settings.routes = [.desktop: .automatic]
        settings.decisionRequiresKey = false
        let automatic = try render(settings)
        let unkeyed = (automatic["global"] as! Object)["model_catalog"] as! Object
        precondition(((unkeyed["deployments"] as! Object)["hosted"] as! Object)["auth"] == nil)
        try checkRejections(settings, disabled: disabled)
        print("PASS RouterConfig aliases, credentials, model selection, privacy and invalid settings")
    }

    private static func targets(_ recipe: Object) -> [String] {
        (recipe["decisions"] as! [Object]).map { (($0["modelRefs"] as! [Object])[0]["model"] as! String) }
    }

    private static func checkListener(_ document: Object) {
        let listener = (document["listeners"] as! [Object])[0]
        precondition(listener["address"] as? String == "127.0.0.1" && listener["port"] as? Int == ports.gateway)
        precondition(listener["api_keys"] as? [String] == ["${VSR_DESKTOP_GATEWAY_KEY}"])
        let apis = listener["apis"] as! [String: Object]
        precondition(Set(apis.keys) == Set(ProviderAPI.allCases.map(\.rawValue)))
        for api in apis.values { precondition(api["models"] as? [String] == Client.allCases.map(\.alias)) }
        let endpoints = document["entrypoints"] as! [Object]
        precondition(endpoints.count == Client.allCases.count)
        for (entry, client) in zip(endpoints, Client.allCases) {
            precondition(entry["model_names"] as? [String] == [client.alias])
            precondition(entry["default"] as? Bool == (client == .desktop))
            precondition(entry["recipe"] as? String == client.rawValue)
        }
        let global = document["global"] as! Object
        let router = global["router"] as! Object
        precondition(router["entrypoints_only"] as? Bool == true && router["list_backend_models"] as? Bool == false)
        let protection = (router["learning"] as! Object)["protection"] as! Object
        precondition(protection["hold_decision_on_tool_turns"] as? Bool == true)
        let services = global["services"] as! Object
        let management = services["management_api"] as! Object
        precondition(management["port"] as? Int == ports.management && management["bind_address"] as? String == "127.0.0.1")
        let auth = management["auth"] as! Object
        precondition(auth["mode"] as? String == "bearer")
        precondition(auth["tokens"] as? [[String: String]] == [["env": "VLLM_SR_DASHBOARD_RECIPE_TOKEN", "role": "admin"]])
        precondition((services["router_replay"] as! Object)["store_backend"] as? String == "memory")
        let observability = services["observability"] as! Object
        for key in ["tracing", "profiling"] {
            precondition((observability[key] as! Object)["enabled"] as? Bool == false)
        }
        let capture = (global["plugins"] as! [Object])[0]["configuration"] as! Object
        precondition(capture["prompt_capture"] as? String == "none")
        for key in ["request_body", "response_body", "session_name", "tool_names", "tool_results"] {
            precondition(capture["capture_" + key] as? Bool == false)
        }
    }

    private static func checkRejections(_ settings: DesktopSettings, disabled: Provider) throws {
        func reject(_ selectedPorts: Ports = ports, _ edit: (inout DesktopSettings) -> Void) throws { // codespell:ignore inout
            var invalid = settings
            edit(&invalid)
            do {
                _ = try RouterConfig.render(invalid, ports: selectedPorts)
                preconditionFailure("Invalid input accepted")
            } catch let issue as DesktopError {
                precondition(!issue.message.isEmpty && !issue.message.contains("sensitive"))
            }
        }
        try reject { $0 = DesktopSettings() }
        try reject { $0.standard = nil }
        try reject { $0.advanced = $0.standard }
        try reject { $0.providers[1].name = " " }
        try reject { $0.providers[1].name = " first " }
        try reject { $0.providers[1].name = "$VSR_APP_KEY" }
        try reject { $0.providers[1].id = disabled.id }
        try reject { $0.providers[1].models = [] }
        try reject { $0.providers[1].models = ["repeat", "repeat"] }
        try reject { $0.routes[.codex] = .fixed(ModelRef(provider: disabled.id, model: "disabled")) }
        try reject { $0.advanced = ModelRef(provider: UUID(), model: "other") }
        try reject(Ports(gateway: 0)) { _ in }
        try reject(Ports(gateway: 65536)) { _ in }
        try reject(Ports(gateway: ports.management, management: ports.management)) { _ in }
        for id in ["", "$VSR_APP_KEY", "sensitive${VSR_PROVIDER_KEY}", "two names", "line\nbreak", "\u{0}"] {
            try reject { $0.decisionModel = id }
            try reject { $0.providers[1].models = [id] }
        }
        for url in ["file:///tmp", "http://remote.example.invalid/v1", "http://localhost.evil.invalid",
                    "https://user:sensitive@example.invalid", "https://host.invalid/v1?q=sensitive",
                    "https://host.invalid#fragment", "https://host.invalid/$VSR_APP_KEY", "https://host.invalid/%2e",
                    "https://host.invalid/../v1", "https://host.invalid:65536", "http://[::1]:\(ports.gateway)"] {
            try reject { $0.decisionEndpoint = url }
            try reject { $0.providers[1].baseURL = url }
        }
        for url in ["https://host.invalid/v1/messages", "https://127.0.0.1/v1", "https://[::1]/v1",
                    "https://-bad.example.invalid", "https://example..invalid", "https://bad!.invalid"] {
            try reject { $0.providers[1].baseURL = url }
        }
    }

    private static func render(_ settings: DesktopSettings) throws -> Object {
        let data = try RouterConfig.render(settings, ports: ports)
        let raw = String(decoding: data, as: UTF8.self)
        precondition(!raw.contains("model_runtime") && !raw.contains("disabled.example.invalid"))
        precondition(raw.contains("systemone") == settings.usesDecision)
        precondition(raw.contains(settings.decisionModel) == settings.usesDecision)
        precondition(raw.contains("VSR_APP_KEY") == (settings.usesDecision && settings.decisionRequiresKey))
        let second = try RouterConfig.render(settings, ports: ports)
        precondition(data == second)
        if let binary = CommandLine.arguments.dropFirst().first {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
            try data.write(to: file, options: .withoutOverwriting)
            defer { try? FileManager.default.removeItem(at: file) }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: binary)
            process.arguments = ["--gateway", "standalone", "--validate-config", "-config", file.path]
            var env = ["VSR_DESKTOP_GATEWAY_KEY": UUID().uuidString,
                       "VLLM_SR_DASHBOARD_RECIPE_TOKEN": String(repeating: "a", count: 64)]
            for provider in settings.providers where provider.enabled && provider.requiresKey {
                env[provider.keyVariable] = UUID().uuidString
            }
            if settings.usesDecision && settings.decisionRequiresKey { env["VSR_APP_KEY"] = UUID().uuidString }
            process.environment = env
            try process.run()
            process.waitUntilExit()
            precondition(process.terminationStatus == 0)
        }
        return try JSONSerialization.jsonObject(with: data) as! Object
    }
}
