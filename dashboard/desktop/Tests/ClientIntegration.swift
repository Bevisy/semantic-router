import Foundation

/// Called by client_integration.py in a private, disposable working directory.
@main
struct ClientIntegration {
    static func main() throws {
        let args = CommandLine.arguments.dropFirst().compactMap { Int($0) }
        guard args.count == 5 else { throw DesktopError("Expected provider and four desktop ports") }
        let endpoint = "http://127.0.0.1:\(args[0])"
        let ports = Ports(gateway: args[1], management: args[2], dashboard: args[3], metrics: args[4])
        let responses = Provider(name: "Responses", baseURL: endpoint + "/v1", api: .responses,
                                 models: ["fixture/default", "fixture/code"], requiresKey: true)
        let messages = Provider(name: "Messages", baseURL: endpoint + "/v1", api: .messages,
                                models: ["fixture/assistant"], requiresKey: true)
        let chat = Provider(name: "Chat", baseURL: endpoint + "/v1", api: .chat,
                            models: ["fixture/pi", "fixture/advanced"], requiresKey: true)
        var settings = DesktopSettings(providers: [responses, messages, chat])
        settings.routes = [.desktop: .automatic, .codex: .fixed(settings.models[1]),
                           .claude: .fixed(settings.models[2]), .pi: .fixed(settings.models[3])]
        settings.standard = settings.models[3]
        settings.advanced = settings.models[4]
        settings.decisionEndpoint = endpoint + "/v1/systemone"

        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let bridge = AgentBridge(home: root.appendingPathComponent(".codex"),
                                 state: root.appendingPathComponent("state"), port: ports.gateway)
        if CommandLine.arguments.contains("--codex") { try bridge.connect() }
        if CommandLine.arguments.contains("--claude") { _ = try bridge.installClaudeLauncher() }
        if CommandLine.arguments.contains("--pi") { _ = try bridge.installPiLauncher() }
        let config = try RouterConfig.render(settings, ports: ports)
        try config.write(to: root.appendingPathComponent("config.yaml"), options: .withoutOverwriting)
        var keys = [responses.keyVariable: "responses-only", messages.keyVariable: "messages-only",
                    chat.keyVariable: "chat-only", "VSR_APP_KEY": "decision-only"]
        if CommandLine.arguments.contains("--claude") || CommandLine.arguments.contains("--pi") {
            // Both automatic targets serve the same ID. Only the path and key distinguish them.
            let first = Provider(name: "First", baseURL: endpoint + "/one/v1",
                                 models: ["fixture/shared"], requiresKey: true)
            let second = Provider(name: "Second", baseURL: endpoint + "/two/v1",
                                  models: first.models, requiresKey: true)
            var tools = DesktopSettings(providers: [first, second], routes: [.desktop: .automatic])
            tools.standard = tools.models[0]
            tools.advanced = tools.models[1]
            tools.decisionEndpoint = settings.decisionEndpoint
            let config = try RouterConfig.render(tools, ports: ports)
            try config.write(to: root.appendingPathComponent("tools.yaml"), options: .withoutOverwriting)
            keys[first.keyVariable] = "standard-only"
            keys[second.keyVariable] = "advanced-only"
        }
        FileHandle.standardOutput.write(try JSONEncoder().encode(keys))
    }
}
