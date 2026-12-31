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
        let messages = Provider(name: "Messages", baseURL: endpoint, api: .messages,
                                models: ["fixture/assistant"], requiresKey: true)
        var settings = DesktopSettings(providers: [responses, messages])
        settings.routes = [.desktop: .fixed(settings.models[0]), .codex: .fixed(settings.models[1]),
                           .claude: .fixed(settings.models[2])]

        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let bridge = AgentBridge(home: root.appendingPathComponent(".codex"),
                                 state: root.appendingPathComponent("state"), port: ports.gateway)
        try bridge.connect()
        _ = try bridge.installClaudeLauncher()
        let config = try RouterConfig.render(settings, ports: ports)
        try config.write(to: root.appendingPathComponent("config.yaml"), options: .withoutOverwriting)
        let keys = [responses.keyVariable: "responses-only", messages.keyVariable: "messages-only"]
        FileHandle.standardOutput.write(try JSONEncoder().encode(keys))
    }
}
